// App.js (Expo / React Native)
import React, { useEffect, useMemo, useRef, useState } from "react";
import {
  SafeAreaView,
  View,
  Text,
  FlatList,
  StyleSheet,
  TouchableOpacity,
  RefreshControl,
  TextInput,
  Platform,
} from "react-native";
import Constants from "expo-constants";

/* ================= Config ================= */
const API_BASE = (Constants.expoConfig?.extra?.API_BASE) ?? "http://127.0.0.1:8080";
const WS_URL   = (Constants.expoConfig?.extra?.WS_URL)   ?? "ws://127.0.0.1:8080";

/* ================ Types =================== */
function fmtTs(ts) {
  try { return new Date(ts).toLocaleTimeString(); } catch { return String(ts); }
}
function commas(n) {
  if (n == null || !isFinite(n)) return "";
  return Number(n).toLocaleString(undefined, { maximumFractionDigits: 2 });
}

/* ================ App ===================== */
export default function App() {
  const [tab, setTab] = useState("Notables"); // Notables | Sweeps | Blocks | Prints | Equities
  const [wsState, setWsState] = useState("closed"); // open / closed / connecting
  const [err, setErr] = useState(null);
  const [refreshing, setRefreshing] = useState(false);

  const [equities, setEquities] = useState([]); // [{symbol,last,bid,ask,iv,ts}]
  const [sweeps, setSweeps] = useState([]);     // newest first in UI
  const [blocks, setBlocks] = useState([]);
  const [prints, setPrints] = useState([]);
  const [notables, setNotables] = useState([]);

  const [minNotional, setMinNotional] = useState("50000");

  // WebSocket connection (auto-reconnect)
  const wsRef = useRef(null);
  const retryRef = useRef(null);

  useEffect(() => {
    let cancelled = false;

    function connect() {
      setWsState("connecting");
      setErr(null);
      try {
        const ws = new WebSocket(`${WS_URL.replace(/\/+$/,"")}/ws`);
        wsRef.current = ws;

        ws.onopen = () => setWsState("open");
        ws.onmessage = (ev) => {
          if (cancelled) return;
          try {
            const msg = JSON.parse(ev.data);
            // shape: { topic, data }
            if (!msg || !msg.topic) return;
            switch (msg.topic) {
              case "equity_ts":
                // data: [{symbol,last,bid,ask,iv,ts}]
                setEquities(msg.data || []);
                break;
              case "sweeps":
                // data: full array snapshot
                setSweeps((msg.data || []).slice().reverse()); // show newest first
                break;
              case "blocks":
                setBlocks((msg.data || []).slice().reverse());
                break;
              case "prints":
                // data: array of *just published* rows; prepend
                setPrints((prev) => (msg.data || []).concat(prev).slice(0, 500));
                break;
              case "notables":
                setNotables(msg.data || []);
                break;
              default:
                break;
            }
          } catch (e) {
            // ignore
          }
        };
        ws.onerror = (e) => {
          setErr("WebSocket error");
        };
        ws.onclose = () => {
          setWsState("closed");
          // backoff reconnect
          clearTimeout(retryRef.current);
          retryRef.current = setTimeout(connect, 1000);
        };
      } catch (e) {
        setWsState("closed");
        setErr(String(e?.message || e));
        clearTimeout(retryRef.current);
        retryRef.current = setTimeout(connect, 1500);
      }
    }

    connect();
    return () => {
      cancelled = true;
      clearTimeout(retryRef.current);
      const ws = wsRef.current;
      wsRef.current = null;
      if (ws && ws.readyState === 1) ws.close();
    };
  }, []);

  // One-shot REST pulls (useful when connecting late or to apply filters)
  const onRefresh = async () => {
    setRefreshing(true);
    setErr(null);
    try {
      // Prices
      const pr = await fetch(`${API_BASE.replace(/\/+$/,"")}/prices`).then(r=>r.json()).catch(()=>null);
      if (pr?.rows) setEquities(pr.rows);

      // Sweeps / Blocks with filter
      const minN = Number(minNotional) || 0;
      const sw = await fetch(`${API_BASE.replace(/\/+$/,"")}/api/flow/sweeps?minNotional=${minN}&limit=200`).then(r=>r.json()).catch(()=>null);
      if (sw?.rows) setSweeps(sw.rows);

      const bl = await fetch(`${API_BASE.replace(/\/+$/,"")}/api/flow/blocks?minNotional=${minN}&limit=50`).then(r=>r.json()).catch(()=>null);
      if (bl?.rows) setBlocks(bl.rows);

      const nt = await fetch(`${API_BASE.replace(/\/+$/,"")}/api/insights/notables?minNotional=${minN}&topN=100`).then(r=>r.json()).catch(()=>null);
      if (nt?.rows) setNotables(nt.rows);
    } catch (e) {
      setErr(String(e?.message || e));
    } finally {
      setRefreshing(false);
    }
  };

  const body = useMemo(() => {
    switch (tab) {
      case "Equities":  return <EquitiesList rows={equities} />;
      case "Prints":    return <FlowList rows={prints}  kind="PRINT" />;
      case "Sweeps":    return <FlowList rows={sweeps}  kind="SWEEP" />;
      case "Blocks":    return <FlowList rows={blocks}  kind="BLOCK" />;
      case "Notables":  return <FlowList rows={notables} kind="NOTABLE" />;
      default:          return <FlowList rows={notables} kind="NOTABLE" />;
    }
  }, [tab, equities, prints, sweeps, blocks, notables]);

  return (
    <SafeAreaView style={styles.safe}>
      <View style={styles.header}>
        <Text style={styles.title}>Futures Flow (IBKR)</Text>
        <View style={styles.row}>
          <StatusPill state={wsState} />
          {err ? <Text style={styles.err}>{String(err)}</Text> : null}
        </View>
        <View style={styles.controls}>
          <Text style={styles.label}>Min Notional</Text>
          <TextInput
            value={minNotional}
            onChangeText={setMinNotional}
            keyboardType="numeric"
            style={styles.input}
            placeholder="50000"
          />
          <TouchableOpacity onPress={onRefresh} style={styles.button}>
            <Text style={styles.buttonText}>Refresh</Text>
          </TouchableOpacity>
        </View>
        <Tabs tab={tab} setTab={setTab} />
      </View>
      <View style={styles.body}>
        <FlatList
          data={[]}
          renderItem={null}
          ListHeaderComponent={null}
          ListEmptyComponent={body}
          refreshControl={
            <RefreshControl refreshing={refreshing} onRefresh={onRefresh} />
          }
        />
      </View>
      <View style={styles.footer}>
        <Text style={styles.meta}>
          {Platform.select({ ios: "iOS", android: "Android", default: "Web" })} · {API_BASE} · {WS_URL}
        </Text>
      </View>
    </SafeAreaView>
  );
}

/* ============== UI Bits =================== */
function Tabs({ tab, setTab }) {
  const tabs = ["Notables","Sweeps","Blocks","Prints","Equities"];
  return (
    <View style={styles.tabs}>
      {tabs.map(t => (
        <TouchableOpacity
          key={t}
          onPress={()=>setTab(t)}
          style={[styles.tab, tab===t && styles.tabActive]}
        >
          <Text style={[styles.tabText, tab===t && styles.tabTextActive]}>{t}</Text>
        </TouchableOpacity>
      ))}
    </View>
  );
}

function StatusPill({ state }) {
  const color =
    state === "open" ? "#0a0" :
    state === "connecting" ? "#c90" : "#a00";
  return (
    <View style={[styles.pill,{ backgroundColor: color }]}>
      <Text style={styles.pillText}>{state}</Text>
    </View>
  );
}

function EquitiesList({ rows }) {
  return (
    <FlatList
      data={(rows||[])}
      keyExtractor={(r)=>r.symbol}
      renderItem={({item})=>(
        <View style={styles.card}>
          <Text style={styles.cardTitle}>{item.symbol}</Text>
          <Text style={styles.line}>Last: {commas(item.last)}  (Bid {commas(item.bid)} / Ask {commas(item.ask)})</Text>
          <Text style={styles.line}>IV: {item.iv==null ? "—" : `${item.iv}%`} · {fmtTs(item.ts)}</Text>
        </View>
      )}
      ListEmptyComponent={<Empty text="No equity ticks yet" />}
      contentContainerStyle={styles.listPad}
    />
  );
}

function FlowList({ rows, kind }) {
  return (
    <FlatList
      data={(rows||[])}
      keyExtractor={(_,i)=>String(i)}
      renderItem={({item})=>(
        <View style={styles.card}>
          <Text style={styles.cardTitle}>
            {kind} • {item.ul} • {item.right}{item.strike} • {item.expiry}
          </Text>
          <Text style={styles.line}>
            Side {item.side || "UNKNOWN"} · Qty {commas(item.qty)} @ {commas(item.price)} · Notional ${commas(item.notional)}
          </Text>
          <Text style={styles.line}>
            Action {item.action||"?"} ({item.action_conf||"?"}) · At {item.at||"?"} · UL {item.ul_px!=null?commas(item.ul_px):"—"}
          </Text>
          <Text style={styles.lineDim}>{fmtTs(item.ts)}</Text>
        </View>
      )}
      ListEmptyComponent={<Empty text={`No ${kind.toLowerCase()} yet`} />}
      contentContainerStyle={styles.listPad}
    />
  );
}

function Empty({ text }) {
  return (
    <View style={styles.empty}>
      <Text style={styles.emptyText}>{text}</Text>
    </View>
  );
}

/* ============== Styles ==================== */
const styles = StyleSheet.create({
  safe: { flex: 1, backgroundColor: "#0b0b0e" },
  header: { padding: 16, gap: 8 },
  title: { color: "white", fontSize: 20, fontWeight: "700" },
  row: { flexDirection: "row", alignItems: "center", gap: 8 },
  err: { color: "#ff8c8c" },
  controls: { flexDirection: "row", gap: 8, alignItems: "center", marginTop: 4 },
  label: { color: "#c7c7cf" },
  input: { backgroundColor: "#14141a", borderWidth: 1, borderColor: "#272733", paddingHorizontal: 10, paddingVertical: 8, color: "white", borderRadius: 8, minWidth: 100 },
  button: { backgroundColor: "#2e7dff", paddingHorizontal: 14, paddingVertical: 10, borderRadius: 10 },
  buttonText: { color: "white", fontWeight: "600" },

  tabs: { flexDirection: "row", gap: 8, marginTop: 8 },
  tab: { paddingHorizontal: 12, paddingVertical: 8, borderRadius: 999, backgroundColor: "#171723" },
  tabActive: { backgroundColor: "#2e7dff" },
  tabText: { color: "#c7c7cf", fontWeight: "600" },
  tabTextActive: { color: "white" },

  body: { flex: 1 },
  listPad: { padding: 12, paddingBottom: 40 },
  card: { backgroundColor: "#111118", borderWidth: 1, borderColor: "#272733", padding: 12, borderRadius: 12, marginBottom: 10 },
  cardTitle: { color: "white", fontWeight: "700", marginBottom: 6 },
  line: { color: "white" },
  lineDim: { color: "#9a9aa3", marginTop: 4 },

  empty: { padding: 24, alignItems: "center", justifyContent: "center" },
  emptyText: { color: "#8a8a93" },

  pill: { paddingHorizontal: 8, paddingVertical: 4, borderRadius: 8 },
  pillText: { color: "white", fontWeight: "700", textTransform: "uppercase", fontSize: 12 },

  footer: { padding: 10, borderTopWidth: 1, borderTopColor: "#1b1b22" },
  meta: { color: "#6f6f79", textAlign: "center" },
});

