// SLA › Trends › On-Time Delivery › facility and city breakdown. Reads sla_otd_breakdown_weekly,
// one row per (product, week, dim, dim_key), written weekly from a VPN laptop by
// scripts/sync_sla_otd_breakdown.py (Jarvis is IP-gated). Counts only; every ratio is derived
// here after summing, same as the other SLA composables. See schema.sql for the column meanings.
import { ref, onMounted, onUnmounted } from "vue";
import { visibleInterval } from "./visibleInterval.js";
import { fetchAllRows } from "./sopPagedFetch.js";

const POLL_INTERVAL_MS = 5 * 60 * 1000;

export function useOtdBreakdownData() {
  const rows = ref([]);
  const loadError = ref("");
  const loaded = ref(false);
  const lastSynced = ref(null);

  async function refresh() {
    const { data, error } = await fetchAllRows("sla_otd_breakdown_weekly");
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
