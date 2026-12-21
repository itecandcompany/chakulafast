import { createFileRoute, Link } from "@tanstack/react-router";
import { useEffect, useState } from "react";
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { toast } from "sonner";
import {
  Check,
  ExternalLink,
  MapPin,
  RefreshCw,
  RotateCcw,
  Search,
  Trash2,
  UtensilsCrossed,
} from "lucide-react";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { Textarea } from "@/components/ui/textarea";
import { Skeleton } from "@/components/ui/skeleton";
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select";
import {
  AlertDialog,
  AlertDialogCancel,
  AlertDialogContent,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogTitle,
} from "@/components/ui/alert-dialog";
import { toUserMessage } from "@/lib/errorMessages";
import { assertServerFnOk } from "@/lib/serverFnErrors";
import { fetchAdminRestaurants } from "@/lib/queries/adminTables";
import { qk } from "@/lib/queryClient";
import { useDebounced } from "@/hooks/useDebounced";
import Paginator from "@/components/admin/Paginator";
import { adminDeleteRestaurant, adminSetRestaurantStatus } from "@/lib/adminRestaurants.functions";
import {
  RESTAURANT_STATUS_COLORS,
  RESTAURANT_STATUS_LABEL,
  type RestaurantStatus,
} from "@/lib/restaurantStatus";
import type { Database } from "@/integrations/supabase/types";

export const Route = createFileRoute("/admin/restaurants")({ component: AdminRestaurants });

type Restaurant = Database["public"]["Tables"]["restaurants"]["Row"];

const STATUS_FILTERS = ["all", "pending_payment", "active", "suspended", "rejected"] as const;

function getModerationTitle(
  moderation: { restaurant: Restaurant; status: RestaurantStatus } | null,
): string {
  if (!moderation) return "Update restaurant listing";
  const { restaurant, status } = moderation;
  if (status === "active") {
    const action = restaurant.status === "pending_payment" ? "Publish" : "Restore";
    return `${action} “${restaurant.name}”?`;
  }
  const action = status === "suspended" ? "Suspend" : "Reject";
  return `${action} “${restaurant.name}”?`;
}

function AdminRestaurants() {
  const queryClient = useQueryClient();
  const [query, setQuery] = useState("");
  const [statusFilter, setStatusFilter] = useState<(typeof STATUS_FILTERS)[number]>("all");
  const [page, setPage] = useState(0);
  const [busyId, setBusyId] = useState<string | null>(null);
  const [deleting, setDeleting] = useState<Restaurant | null>(null);
  const [moderating, setModerating] = useState<{
    restaurant: Restaurant;
    status: RestaurantStatus;
  } | null>(null);
  const [moderationNote, setModerationNote] = useState("");

  const debouncedQuery = useDebounced(query);
  const filters = { query: debouncedQuery, status: statusFilter, page };

  useEffect(() => {
    setPage(0);
  }, [debouncedQuery, statusFilter]);

  const { data, isPending, isFetching, error, refetch } = useQuery({
    queryKey: qk.adminRestaurants(filters),
    queryFn: () => fetchAdminRestaurants(filters),
    placeholderData: (prev) => prev,
  });

  const restaurants = data?.rows ?? [];
  const total = data?.total ?? 0;

  const load = () => queryClient.invalidateQueries({ queryKey: ["admin", "restaurants"] });

  const applyStatus = async (
    restaurant: Restaurant,
    status: RestaurantStatus,
    reason: string | null,
  ) => {
    setBusyId(restaurant.id);
    try {
      assertServerFnOk(
        await adminSetRestaurantStatus({
          data: { restaurantId: restaurant.id, status, reason },
        }),
        "update that listing",
      );
      toast.success(
        status === "active"
          ? `${restaurant.name} is live — customers can find it now.`
          : `${restaurant.name} → ${RESTAURANT_STATUS_LABEL[status]}`,
      );
      await load();
      return true;
    } catch (err) {
      toast.error(toUserMessage(err, "Couldn't update that listing."));
      return false;
    } finally {
      setBusyId(null);
    }
  };

  const setStatus = (restaurant: Restaurant, status: RestaurantStatus) => {
    if (status === "active" || status === "suspended" || status === "rejected") {
      setModerationNote(
        status === "active"
          ? restaurant.status === "pending_payment"
            ? "Cash received in person"
            : "Issue resolved"
          : "",
      );
      setModerating({ restaurant, status });
      return;
    }
    void applyStatus(restaurant, status, null);
  };

  const approve = (restaurant: Restaurant) => {
    setModerationNote(
      restaurant.status === "pending_payment" ? "Cash received in person" : "Issue resolved",
    );
    setModerating({ restaurant, status: "active" });
  };

  const confirmModeration = async () => {
    if (!moderating || busyId !== null) return;
    const saved = await applyStatus(
      moderating.restaurant,
      moderating.status,
      moderationNote.trim() || null,
    );
    if (saved) setModerating(null);
  };

  const confirmDelete = async () => {
    if (!deleting || busyId !== null) return;
    const target = deleting;
    setBusyId(target.id);
    try {
      assertServerFnOk(
        await adminDeleteRestaurant({ data: { restaurantId: target.id } }),
        "delete that listing",
      );
      toast.success(`${target.name} deleted`);
      setDeleting(null);
      await load();
    } catch (err) {
      toast.error(toUserMessage(err, "Couldn't delete that listing."));
    } finally {
      setBusyId(null);
    }
  };

  return (
    <div className="mx-auto max-w-5xl space-y-4">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <div>
          <h1 className="font-display text-xl font-bold">Restaurants</h1>
          <p className="text-sm text-muted-foreground">
            {isPending ? "Loading…" : `${total} registered`}
          </p>
        </div>
        <Button variant="outline" size="sm" onClick={load}>
          <RefreshCw className="h-3.5 w-3.5" />
          Refresh
        </Button>
      </div>

      <div className="flex flex-wrap gap-2">
        <div className="relative min-w-56 flex-1">
          <Search className="pointer-events-none absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-muted-foreground" />
          <Input
            value={query}
            onChange={(e) => setQuery(e.target.value)}
            placeholder="Search by name, town or address"
            className="pl-9"
          />
        </div>
        <Select
          value={statusFilter}
          onValueChange={(v) => setStatusFilter(v as (typeof STATUS_FILTERS)[number])}
        >
          <SelectTrigger className="w-48" aria-label="Filter by status">
            <SelectValue />
          </SelectTrigger>
          <SelectContent>
            {STATUS_FILTERS.map((status) => (
              <SelectItem key={status} value={status}>
                {status === "all" ? "All statuses" : RESTAURANT_STATUS_LABEL[status]}
              </SelectItem>
            ))}
          </SelectContent>
        </Select>
      </div>

      {error && (
        <div
          role="alert"
          className="flex flex-wrap items-center justify-between gap-2 rounded-xl bg-destructive/10 p-3 text-sm text-destructive"
        >
          <span>{toUserMessage(error, "Couldn't load restaurants.")}</span>
          <Button variant="outline" size="sm" onClick={() => void refetch()} disabled={isFetching}>
            Try again
          </Button>
        </div>
      )}

      {isPending && (
        <div className="space-y-2">
          {[0, 1, 2].map((i) => (
            <Skeleton key={i} className="h-24 w-full rounded-2xl" />
          ))}
        </div>
      )}

      {!isPending && !error && restaurants.length === 0 && (
        <p className="rounded-2xl border border-dashed p-8 text-center text-sm text-muted-foreground">
          No restaurants match those filters.
        </p>
      )}

      <div className="space-y-2">
        {restaurants.map((restaurant) => (
          <div
            key={restaurant.id}
            className="flex flex-wrap items-center gap-3 rounded-2xl border bg-card p-3 shadow-card"
          >
            <div className="h-14 w-14 shrink-0 overflow-hidden rounded-xl bg-muted">
              {restaurant.logo_url ? (
                <img src={restaurant.logo_url} alt="" className="h-full w-full object-cover" />
              ) : (
                <span className="grid h-full w-full place-items-center text-muted-foreground">
                  <UtensilsCrossed className="h-5 w-5" />
                </span>
              )}
            </div>

            <div className="min-w-40 flex-1">
              <div className="flex items-center gap-2">
                <p className="truncate font-semibold">{restaurant.name}</p>
                <span
                  className={`shrink-0 rounded-full px-2 py-0.5 text-[11px] font-semibold ${RESTAURANT_STATUS_COLORS[restaurant.status]}`}
                >
                  {RESTAURANT_STATUS_LABEL[restaurant.status]}
                </span>
              </div>
              <p className="flex items-center gap-1 truncate text-xs text-muted-foreground">
                <MapPin className="h-3 w-3 shrink-0" />
                {restaurant.town} · {restaurant.address}
              </p>
              <p className="text-xs text-muted-foreground">
                Registered {new Date(restaurant.created_at).toLocaleDateString()}
                {restaurant.rating_count > 0 &&
                  ` · ${Number(restaurant.rating).toFixed(1)}★ (${restaurant.rating_count})`}
              </p>
              {restaurant.suspended_reason && (
                <p className="mt-0.5 text-xs text-destructive">{restaurant.suspended_reason}</p>
              )}
            </div>

            <div className="flex shrink-0 flex-wrap items-center gap-2">
              {restaurant.status === "active" && (
                <Button asChild variant="ghost" size="icon" className="h-9 w-9">
                  <Link
                    to="/r/$slug"
                    params={{ slug: restaurant.slug }}
                    aria-label={`View ${restaurant.name}`}
                  >
                    <ExternalLink className="h-4 w-4" />
                  </Link>
                </Button>
              )}

              {/* The commonest action in the console gets a button, not a
                  fourth option inside a dropdown. A listing sitting at
                  pending_payment is a restaurant that has done everything
                  asked of it and is waiting on this one click. */}
              {restaurant.status === "pending_payment" && (
                <Button
                  size="sm"
                  className="h-9"
                  onClick={() => approve(restaurant)}
                  disabled={busyId === restaurant.id}
                >
                  <Check className="h-3.5 w-3.5" />
                  Approve
                </Button>
              )}

              {(restaurant.status === "suspended" || restaurant.status === "rejected") && (
                <Button
                  variant="outline"
                  size="sm"
                  className="h-9"
                  onClick={() => approve(restaurant)}
                  disabled={busyId === restaurant.id}
                >
                  <RotateCcw className="h-3.5 w-3.5" />
                  Restore
                </Button>
              )}

              <Select
                value={restaurant.status}
                onValueChange={(v) => setStatus(restaurant, v as RestaurantStatus)}
                disabled={busyId === restaurant.id}
              >
                <SelectTrigger className="h-9 w-44" aria-label={`Status of ${restaurant.name}`}>
                  <SelectValue />
                </SelectTrigger>
                <SelectContent>
                  <SelectItem value="pending_payment">
                    {RESTAURANT_STATUS_LABEL.pending_payment}
                  </SelectItem>
                  <SelectItem value="active">{RESTAURANT_STATUS_LABEL.active}</SelectItem>
                  <SelectItem value="suspended">{RESTAURANT_STATUS_LABEL.suspended}</SelectItem>
                  <SelectItem value="rejected">{RESTAURANT_STATUS_LABEL.rejected}</SelectItem>
                </SelectContent>
              </Select>

              <Button
                variant="ghost"
                size="icon"
                className="h-9 w-9 text-muted-foreground"
                aria-label={`Delete ${restaurant.name}`}
                onClick={() => setDeleting(restaurant)}
              >
                <Trash2 className="h-4 w-4" />
              </Button>
            </div>
          </div>
        ))}
      </div>

      {!isPending && !error && (
        <Paginator
          page={page}
          total={total}
          rows={restaurants.length}
          onPage={setPage}
          busy={isFetching}
        />
      )}

      <AlertDialog
        open={deleting !== null}
        onOpenChange={(open) => !open && busyId === null && setDeleting(null)}
      >
        <AlertDialogContent>
          <AlertDialogHeader>
            <AlertDialogTitle>Delete “{deleting?.name}”?</AlertDialogTitle>
            <AlertDialogDescription>
              This permanently removes the listing, its menu and its opening hours. It only works
              for a restaurant that has never taken an order — anything with history has to be
              suspended instead, which hides it from customers just as effectively.
            </AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogCancel disabled={busyId !== null}>Cancel</AlertDialogCancel>
            <Button
              variant="destructive"
              onClick={() => void confirmDelete()}
              disabled={busyId !== null}
            >
              {busyId === deleting?.id ? "Deleting…" : "Delete"}
            </Button>
          </AlertDialogFooter>
        </AlertDialogContent>
      </AlertDialog>

      <AlertDialog
        open={moderating !== null}
        onOpenChange={(open) => !open && busyId === null && setModerating(null)}
      >
        <AlertDialogContent>
          <AlertDialogHeader>
            <AlertDialogTitle>{getModerationTitle(moderating)}</AlertDialogTitle>
            <AlertDialogDescription>
              Add a note to the admin activity log. The restaurant owner can see the reason when
              a listing is suspended or rejected.
            </AlertDialogDescription>
          </AlertDialogHeader>
          <div className="space-y-1.5">
            <label htmlFor="restaurant-moderation-note" className="text-sm font-medium">
              Audit note or reason
            </label>
            <Textarea
              id="restaurant-moderation-note"
              value={moderationNote}
              onChange={(event) => setModerationNote(event.target.value)}
              maxLength={280}
              rows={3}
              placeholder="Add a short note for the activity log"
            />
            <p className="text-right text-xs text-muted-foreground">{moderationNote.length}/280</p>
          </div>
          <AlertDialogFooter>
            <AlertDialogCancel disabled={busyId !== null}>Cancel</AlertDialogCancel>
            <Button
              variant={
                moderating?.status === "suspended" || moderating?.status === "rejected"
                  ? "destructive"
                  : "default"
              }
              onClick={() => void confirmModeration()}
              disabled={moderating === null || busyId !== null}
            >
              {busyId === moderating?.restaurant.id ? "Saving…" : "Save status"}
            </Button>
          </AlertDialogFooter>
        </AlertDialogContent>
      </AlertDialog>
    </div>
  );
}
