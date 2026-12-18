-- ChakulaFast — atomic checkout, reliable cooking windows and arrival guards.
--
-- The browser must never create an order row and its items in separate
-- requests. This migration makes the database the single authority for
-- pricing, prep time, hours and capacity, and serializes all writes per kitchen.

DROP POLICY IF EXISTS "Customer places own order" ON public.orders;
DROP POLICY IF EXISTS "Customer fills own basket" ON public.order_items;
DROP POLICY IF EXISTS "Customer removes own basket lines" ON public.order_items;
REVOKE INSERT ON public.orders, public.order_items FROM anon, authenticated;
REVOKE DELETE ON public.order_items FROM anon, authenticated;

-- An arrival reservation cannot be edited directly after placement. GPS
-- changes must pass through apply_order_ping() and the kitchen capacity lock.
CREATE OR REPLACE FUNCTION public.guard_order_update()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  uid UUID := auth.uid();
  is_customer BOOLEAN;
  is_vendor BOOLEAN;
BEGIN
  NEW.accepted_at  := COALESCE(OLD.accepted_at,  CASE WHEN NEW.status = 'accepted'  THEN now() END);
  NEW.preparing_at := COALESCE(OLD.preparing_at, CASE WHEN NEW.status = 'preparing' THEN now() END);
  NEW.ready_at     := COALESCE(OLD.ready_at,     CASE WHEN NEW.status = 'ready'     THEN now() END);
  NEW.completed_at := COALESCE(OLD.completed_at, CASE WHEN NEW.status = 'completed' THEN now() END);
  NEW.cancelled_at := COALESCE(OLD.cancelled_at, CASE WHEN NEW.status = 'cancelled' THEN now() END);

  IF pg_trigger_depth() > 1 OR uid IS NULL THEN
    RETURN NEW;
  END IF;

  IF public.has_role(uid, 'admin') THEN
    RETURN NEW;
  END IF;

  is_customer := uid = OLD.customer_id;
  is_vendor := EXISTS (
    SELECT 1 FROM public.restaurants r
    WHERE r.id = OLD.restaurant_id AND r.owner_id = uid
  );

  IF NOT (is_customer OR is_vendor) THEN
    RAISE EXCEPTION 'Not authorized to update this order';
  END IF;

  IF NEW.code IS DISTINCT FROM OLD.code
     OR NEW.customer_id IS DISTINCT FROM OLD.customer_id
     OR NEW.restaurant_id IS DISTINCT FROM OLD.restaurant_id
     OR NEW.subtotal IS DISTINCT FROM OLD.subtotal
     OR NEW.total IS DISTINCT FROM OLD.total
     OR NEW.prep_minutes IS DISTINCT FROM OLD.prep_minutes
     OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
    RAISE EXCEPTION 'Order details cannot be changed after it is placed';
  END IF;

  IF is_customer THEN
    IF NEW.arrival_mode IS DISTINCT FROM OLD.arrival_mode
       OR NEW.arrival_minutes IS DISTINCT FROM OLD.arrival_minutes
       OR NEW.expected_arrival_at IS DISTINCT FROM OLD.expected_arrival_at
       OR NEW.customer_lat IS DISTINCT FROM OLD.customer_lat
       OR NEW.customer_lng IS DISTINCT FROM OLD.customer_lng THEN
      RAISE EXCEPTION 'Arrival time and location cannot be changed after placing the order';
    END IF;

    IF NEW.status IS DISTINCT FROM OLD.status
       AND NOT (NEW.status = 'cancelled' AND OLD.status IN ('pending', 'accepted')) THEN
      RAISE EXCEPTION 'Order can only be cancelled before the kitchen starts cooking';
    END IF;
  ELSE
    IF NEW.status IS DISTINCT FROM OLD.status AND NOT (
         (OLD.status = 'pending'   AND NEW.status IN ('accepted', 'cancelled'))
      OR (OLD.status = 'accepted'  AND NEW.status IN ('preparing', 'cancelled'))
      OR (OLD.status = 'preparing' AND NEW.status IN ('ready', 'cancelled'))
      OR (OLD.status = 'ready'     AND NEW.status IN ('completed', 'cancelled'))
    ) THEN
      RAISE EXCEPTION 'Order status cannot move from % to %', OLD.status, NEW.status;
    END IF;

    IF NEW.arrival_mode IS DISTINCT FROM OLD.arrival_mode
       OR NEW.arrival_minutes IS DISTINCT FROM OLD.arrival_minutes
       OR NEW.expected_arrival_at IS DISTINCT FROM OLD.expected_arrival_at
       OR NEW.note IS DISTINCT FROM OLD.note
       OR NEW.customer_phone IS DISTINCT FROM OLD.customer_phone
       OR NEW.customer_lat IS DISTINCT FROM OLD.customer_lat
       OR NEW.customer_lng IS DISTINCT FROM OLD.customer_lng THEN
      RAISE EXCEPTION 'The kitchen cannot change the customer arrival details';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

-- Preserve the validated prep snapshot supplied by place_order(). Trusted
-- internal inserts with no prep snapshot still use restaurant average prep.
CREATE OR REPLACE FUNCTION public.prepare_order()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.code IS NULL OR NEW.code = '' THEN
    NEW.code := public.gen_order_code();
  END IF;

  NEW.expected_arrival_at := now() + make_interval(mins => NEW.arrival_minutes);
  NEW.subtotal := 0;
  NEW.total := 0;
  NEW.prep_minutes := GREATEST(COALESCE(NEW.prep_minutes, 0), 0);
  NEW.accepted_at := NULL;
  NEW.preparing_at := NULL;
  NEW.ready_at := NULL;
  NEW.completed_at := NULL;
  NEW.cancelled_at := NULL;
  NEW.cancel_reason := NULL;

  RETURN NEW;
END;
$$;

-- A transaction-level lock serializes all checkouts and live arrival changes
-- for one kitchen. The trigger is retained as a second line of defence.
CREATE OR REPLACE FUNCTION public.enforce_kitchen_capacity()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  cap INT;
  avg_prep INT;
  width INT;
  load INT;
BEGIN
  PERFORM pg_advisory_xact_lock(
    hashtextextended('chakulafast:kitchen:' || NEW.restaurant_id::text, 0)
  );

  SELECT kitchen_capacity, avg_prep_minutes
    INTO cap, avg_prep
  FROM public.restaurants
  WHERE id = NEW.restaurant_id
  FOR UPDATE;

  IF cap IS NULL OR cap <= 0 THEN
    RETURN NEW;
  END IF;

  width := COALESCE(NULLIF(NEW.prep_minutes, 0), avg_prep);
  load := public.kitchen_load(
    NEW.restaurant_id,
    NEW.expected_arrival_at - make_interval(mins => width),
    NEW.expected_arrival_at
  );

  IF load >= cap THEN
    RAISE EXCEPTION 'KITCHEN_FULL'
      USING HINT = 'The kitchen is fully booked for that arrival time.',
            ERRCODE = 'check_violation';
  END IF;

  RETURN NEW;
END;
$$;

-- GPS pings use the same lock. If a new ETA would overbook the kitchen, record
-- the customer location but keep the already-reserved arrival window.
CREATE OR REPLACE FUNCTION public.apply_order_ping()
RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_order public.orders%ROWTYPE;
  v_capacity INT;
  v_avg_prep INT;
  v_prep INT;
  v_candidate TIMESTAMPTZ := now() + make_interval(mins => NEW.eta_minutes);
  v_busy INT := 0;
BEGIN
  IF NEW.eta_minutes IS NULL THEN
    RETURN NULL;
  END IF;

  SELECT * INTO v_order
  FROM public.orders
  WHERE id = NEW.order_id;

  IF NOT FOUND OR v_order.arrival_mode <> 'gps'
     OR v_order.status NOT IN ('pending', 'accepted', 'preparing', 'ready') THEN
    RETURN NULL;
  END IF;

  PERFORM pg_advisory_xact_lock(
    hashtextextended('chakulafast:kitchen:' || v_order.restaurant_id::text, 0)
  );

  SELECT * INTO v_order
  FROM public.orders
  WHERE id = NEW.order_id
  FOR UPDATE;

  IF NOT FOUND OR v_order.arrival_mode <> 'gps'
     OR v_order.status NOT IN ('pending', 'accepted', 'preparing', 'ready') THEN
    RETURN NULL;
  END IF;

  SELECT kitchen_capacity, avg_prep_minutes
    INTO v_capacity, v_avg_prep
  FROM public.restaurants
  WHERE id = v_order.restaurant_id
  FOR UPDATE;

  v_prep := COALESCE(NULLIF(v_order.prep_minutes, 0), v_avg_prep);

  IF COALESCE(v_capacity, 0) > 0 THEN
    SELECT count(*)::INT INTO v_busy
    FROM public.orders o
    WHERE o.restaurant_id = v_order.restaurant_id
      AND o.id <> v_order.id
      AND o.status IN ('pending', 'accepted', 'preparing', 'ready')
      AND o.expected_arrival_at > v_candidate - make_interval(mins => v_prep)
      AND public.order_cook_start(
        o.expected_arrival_at,
        o.prep_minutes,
        v_avg_prep
      ) < v_candidate;
  END IF;

  IF COALESCE(v_capacity, 0) > 0 AND v_busy >= v_capacity THEN
    UPDATE public.orders
       SET customer_lat = NEW.lat,
           customer_lng = NEW.lng
     WHERE id = v_order.id;
    RETURN NULL;
  END IF;

  UPDATE public.orders
     SET expected_arrival_at = v_candidate,
         customer_lat = NEW.lat,
         customer_lng = NEW.lng
   WHERE id = v_order.id;

  RETURN NULL;
END;
$$;

-- A closing instant is exclusive: 18:00–02:00 is not open at 02:00.
CREATE OR REPLACE FUNCTION public.is_restaurant_open(
  _restaurant_id UUID,
  _at TIMESTAMPTZ DEFAULT now()
)
RETURNS BOOLEAN
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE
  local_ts TIMESTAMP;
  h RECORD;
BEGIN
  local_ts := _at AT TIME ZONE 'Africa/Dar_es_Salaam';

  SELECT * INTO h
  FROM public.restaurant_hours
  WHERE restaurant_id = _restaurant_id
    AND day_of_week = EXTRACT(DOW FROM local_ts)::smallint;

  IF FOUND AND NOT h.is_closed THEN
    -- An overnight row belongs to the day it opens, not the early morning
    -- hours of that same day.
    IF h.closes_at <= h.opens_at THEN
      IF local_ts::time >= h.opens_at THEN
        RETURN true;
      END IF;
    ELSIF local_ts::time >= h.opens_at AND local_ts::time < h.closes_at THEN
      RETURN true;
    END IF;
  END IF;

  -- The early-morning tail belongs to yesterday's overnight opening window.
  SELECT * INTO h
  FROM public.restaurant_hours
  WHERE restaurant_id = _restaurant_id
    AND day_of_week = EXTRACT(DOW FROM (local_ts - interval '1 day'))::smallint;

  IF FOUND AND NOT h.is_closed
     AND h.closes_at <= h.opens_at
     AND local_ts::time < h.closes_at THEN
    RETURN true;
  END IF;

  RETURN false;
END;
$$;

-- One authenticated RPC validates and commits the complete basket atomically.
CREATE OR REPLACE FUNCTION public.place_order(
  _restaurant UUID,
  _arrival_mode TEXT,
  _arrival_minutes INT,
  _note TEXT,
  _customer_phone TEXT,
  _customer_lat DOUBLE PRECISION,
  _customer_lng DOUBLE PRECISION,
  _items JSONB
)
RETURNS TABLE (
  id UUID,
  code TEXT,
  expected_arrival_at TIMESTAMPTZ,
  prep_minutes INT,
  total NUMERIC
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_customer UUID := auth.uid();
  v_restaurant public.restaurants%ROWTYPE;
  v_line RECORD;
  v_order_id UUID;
  v_order public.orders%ROWTYPE;
  v_item_count INT := 0;
  v_valid_count INT := 0;
  v_max_prep INT := 0;
  v_busy INT := 0;
  v_expected TIMESTAMPTZ;
BEGIN
  IF v_customer IS NULL THEN
    RAISE EXCEPTION 'You must sign in before placing an order';
  END IF;

  IF _restaurant IS NULL THEN
    RAISE EXCEPTION 'Choose a restaurant before placing an order';
  END IF;

  IF _arrival_mode IS NULL OR _arrival_mode NOT IN ('manual', 'gps') THEN
    RAISE EXCEPTION 'Choose a valid arrival method';
  END IF;

  IF _arrival_minutes IS NULL OR _arrival_minutes NOT BETWEEN 1 AND 240 THEN
    RAISE EXCEPTION 'Choose an arrival time between 1 and 240 minutes';
  END IF;

  IF _note IS NOT NULL AND length(btrim(_note)) > 280 THEN
    RAISE EXCEPTION 'Your order note is too long';
  END IF;

  IF _customer_phone IS NOT NULL
     AND length(btrim(_customer_phone)) NOT BETWEEN 7 AND 30 THEN
    RAISE EXCEPTION 'Please provide a valid phone number';
  END IF;

  IF (_customer_lat IS NULL) <> (_customer_lng IS NULL)
     OR (_customer_lat IS NOT NULL AND _customer_lat NOT BETWEEN -90 AND 90)
     OR (_customer_lng IS NOT NULL AND _customer_lng NOT BETWEEN -180 AND 180) THEN
    RAISE EXCEPTION 'Location coordinates are invalid';
  END IF;

  IF _arrival_mode = 'gps' AND (_customer_lat IS NULL OR _customer_lng IS NULL) THEN
    RAISE EXCEPTION 'A location is required for GPS arrival estimates';
  END IF;

  IF _items IS NULL OR jsonb_typeof(_items) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'Your basket is invalid. Please review it and try again';
  END IF;

  SELECT count(*)::INT INTO v_item_count
  FROM jsonb_array_elements(_items);

  IF v_item_count = 0 THEN
    RAISE EXCEPTION 'Your basket is empty';
  END IF;

  IF v_item_count > 30 THEN
    RAISE EXCEPTION 'Your basket has too many items';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM jsonb_array_elements(_items) AS element(value)
    WHERE jsonb_typeof(element.value) IS DISTINCT FROM 'object'
       OR jsonb_typeof(element.value -> 'menu_item_id') IS DISTINCT FROM 'string'
       OR (element.value ->> 'menu_item_id') !~
          '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
       OR jsonb_typeof(element.value -> 'qty') IS DISTINCT FROM 'number'
       OR (element.value ->> 'qty') !~ '^([1-9]|[1-4][0-9]|50)$'
  ) THEN
    RAISE EXCEPTION 'Your basket contains invalid items. Please review it and try again';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('chakulafast:kitchen:' || _restaurant::text, 0)
  );

  SELECT * INTO v_restaurant
  FROM public.restaurants r
  WHERE r.id = _restaurant
  FOR UPDATE;

  IF NOT FOUND OR v_restaurant.status <> 'active'
     OR NOT v_restaurant.is_accepting_orders THEN
    RAISE EXCEPTION 'This restaurant is not accepting pre-orders right now';
  END IF;

  v_expected := pg_catalog.transaction_timestamp()
    + pg_catalog.make_interval(mins => _arrival_minutes);

  IF NOT public.is_restaurant_open(_restaurant, v_expected) THEN
    RAISE EXCEPTION 'This restaurant is not open at the selected arrival time';
  END IF;

  -- Lock menu rows until commit so price, availability and prep cannot change
  -- after validation but before prepare_order_item() snapshots each line.
  FOR v_line IN
    SELECT mi.id, mi.restaurant_id, mi.is_available, mi.prep_minutes
    FROM jsonb_to_recordset(_items) AS requested(menu_item_id UUID, qty INT)
    JOIN public.menu_items mi ON mi.id = requested.menu_item_id
    FOR SHARE OF mi
  LOOP
    v_valid_count := v_valid_count + 1;

    IF v_line.restaurant_id <> _restaurant THEN
      RAISE EXCEPTION 'That dish is not available at this restaurant';
    END IF;

    IF NOT v_line.is_available THEN
      RAISE EXCEPTION 'That dish is out of stock right now';
    END IF;

    v_max_prep := GREATEST(v_max_prep, v_line.prep_minutes);
  END LOOP;

  IF v_valid_count <> v_item_count THEN
    RAISE EXCEPTION 'Your basket contains invalid items. Please refresh the menu and try again';
  END IF;

  IF _arrival_minutes < v_max_prep THEN
    RAISE EXCEPTION 'Please choose an arrival time at least % minutes away', v_max_prep;
  END IF;

  IF v_restaurant.kitchen_capacity > 0 THEN
    SELECT count(*)::INT INTO v_busy
    FROM public.orders o
    WHERE o.restaurant_id = _restaurant
      AND o.status IN ('pending', 'accepted', 'preparing', 'ready')
      AND o.expected_arrival_at > v_expected - pg_catalog.make_interval(mins => v_max_prep)
      AND public.order_cook_start(
        o.expected_arrival_at,
        o.prep_minutes,
        v_restaurant.avg_prep_minutes
      ) < v_expected;

    IF v_busy >= v_restaurant.kitchen_capacity THEN
      RAISE EXCEPTION 'KITCHEN_FULL'
        USING HINT = 'The kitchen is fully booked for that arrival time.',
              ERRCODE = 'check_violation';
    END IF;
  END IF;

  INSERT INTO public.orders AS created_order (
    customer_id, restaurant_id, arrival_mode, arrival_minutes, note,
    customer_phone, customer_lat, customer_lng, prep_minutes
  )
  VALUES (
    v_customer, _restaurant, _arrival_mode, _arrival_minutes,
    NULLIF(btrim(COALESCE(_note, '')), ''),
    NULLIF(btrim(COALESCE(_customer_phone, '')), ''),
    _customer_lat, _customer_lng, v_max_prep
  )
  RETURNING created_order.id INTO v_order_id;

  INSERT INTO public.order_items (
    order_id, menu_item_id, name, unit_price, prep_minutes, qty
  )
  SELECT
    v_order_id, mi.id, mi.name, mi.price, mi.prep_minutes, requested.qty
  FROM jsonb_to_recordset(_items) AS requested(menu_item_id UUID, qty INT)
  JOIN public.menu_items mi ON mi.id = requested.menu_item_id
  WHERE mi.restaurant_id = _restaurant
    AND mi.is_available;

  SELECT * INTO v_order
  FROM public.orders o
  WHERE o.id = v_order_id;

  RETURN QUERY
  SELECT v_order.id, v_order.code, v_order.expected_arrival_at, v_order.prep_minutes, v_order.total;
END;
$$;

REVOKE ALL ON FUNCTION public.place_order(
  UUID, TEXT, INT, TEXT, TEXT, DOUBLE PRECISION, DOUBLE PRECISION, JSONB
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.place_order(
  UUID, TEXT, INT, TEXT, TEXT, DOUBLE PRECISION, DOUBLE PRECISION, JSONB
) TO authenticated;
