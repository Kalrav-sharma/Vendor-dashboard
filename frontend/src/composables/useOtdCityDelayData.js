// SLA › Trends › On-Time Delivery › "Delivery city summary". Reads sla_otd_city_delay_weekly, one row per
// (product, week, delivery city, days late) with the delivered-order count; written weekly from a VPN laptop
// by scripts/sync_sla_otd_breakdown.py. delay_days 0 = on time, 15 = 15 or more days late.
import { ref, onMounted, onUnmounted } from "vue";
import { visibleInterval } from "./visibleInterval.js";
import { fetchAllRows } from "./sopPagedFetch.js";

const POLL_INTERVAL_MS = 5 * 60 * 1000;

export function useOtdCityDelayData() {
  const rows = ref([]);
  const loadError = ref("");
  const loaded = ref(false);
  const lastSynced = ref(null);

  async function refresh() {
    const { data, error } = await fetchAllRows("sla_otd_city_delay_weekly");
    if (error) { loadError.value = error.message; loaded.value = true; return; }
    loadError.value = "";
    rows.value = data;
    lastSynced.value = data.reduce((m, r) => (!m || r.synced_at > m ? r.synced_at : m), null);
    loaded.value = true;
  }

  let timer = null;
  onMounted(() => { refresh(); timer = visibleInterval(refresh, POLL_INTERVAL_MS); });
  onUnmounted(() => clearInterval(timer));

  return { rows, loadError, loaded, lastSynced, refresh };
}

// Order-level rows behind one category cell of the city summary (sla_otd_city_orders). Fetched on click,
// not polled: the table holds every delivered order of the window (~25k rows).
export async function fetchCityOrders(product, city, weekStart, weekStarts) {
  return fetchAllRows("sla_otd_city_orders", q => {
    q = q.eq("product", product).eq("city", city);
    return weekStart === "all" ? q.in("week_start", weekStarts) : q.eq("week_start", weekStart);
  });
}
