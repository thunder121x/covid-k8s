import { useEffect, useMemo, useRef, useState } from "react";
import {
  MapContainer,
  Marker,
  Popup,
  TileLayer,
  ZoomControl,
} from "react-leaflet";
import L from "leaflet";
import RefreshIcon from "@mui/icons-material/Refresh";
import AirIcon from "@mui/icons-material/Air";
import SpeedIcon from "@mui/icons-material/Speed";
import WarningAmberIcon from "@mui/icons-material/WarningAmber";
import PlaceIcon from "@mui/icons-material/Place";
import "leaflet/dist/leaflet.css";
import "./App.css";

const configuredApiBaseUrl = import.meta.env.VITE_API_BASE_URL;
const API_BASE_URL =
  configuredApiBaseUrl === undefined
    ? "/api"
    : configuredApiBaseUrl.replace(/\/$/, "");
const API_URL = `${API_BASE_URL}/aqi`;
const REFRESH_INTERVAL_MS = 30000;

const DISTRICT_LOCATIONS = {
  Bangkok: { lat: 13.7563, lng: 100.5018, label: "Bangkok" },
  "Pathum Wan": { lat: 13.7466, lng: 100.5347, label: "Pathum Wan" },
  "Din Daeng": { lat: 13.7698, lng: 100.5527, label: "Din Daeng" },
  Chatuchak: { lat: 13.815, lng: 100.56, label: "Chatuchak" },
  "Bang Na": { lat: 13.6682, lng: 100.614, label: "Bang Na" },
  "Lat Phrao": { lat: 13.8036, lng: 100.6075, label: "Lat Phrao" },
  "Bang Kapi": { lat: 13.7658, lng: 100.6478, label: "Bang Kapi" },
  Thonburi: { lat: 13.725, lng: 100.4851, label: "Thonburi" },
};

const SAMPLE_DATA = [
  { district: "Bangkok", aqi: 43, last_reading: null },
  { district: "Pathum Wan", aqi: 67, last_reading: null },
  { district: "Din Daeng", aqi: 102, last_reading: null },
  { district: "Chatuchak", aqi: 164, last_reading: null },
  { district: "Bang Na", aqi: 33, last_reading: null },
];

const LEVELS = [
  { max: 50, label: "Good", shortLabel: "Good", color: "#22c55e" },
  { max: 100, label: "Moderate", shortLabel: "Moderate", color: "#e6b41c" },
  { max: 150, label: "Unhealthy for sensitive groups", shortLabel: "Sensitive", color: "#fb923c" },
  { max: 200, label: "Unhealthy", shortLabel: "Unhealthy", color: "#ef4444" },
  { max: 300, label: "Very unhealthy", shortLabel: "Very high", color: "#9333ea" },
  { max: Infinity, label: "Hazardous", shortLabel: "Hazardous", color: "#881337" },
];

function getLevel(aqi) {
  return LEVELS.find((level) => aqi <= level.max) || LEVELS[LEVELS.length - 1];
}

function getFallbackLocation(district) {
  const seed = [...district].reduce((total, char) => total + char.charCodeAt(0), 0);
  const latOffset = ((seed % 15) - 7) * 0.009;
  const lngOffset = (((seed * 3) % 15) - 7) * 0.01;

  return {
    lat: 13.7563 + latOffset,
    lng: 100.5018 + lngOffset,
    label: district,
  };
}

function normalizeReading(reading) {
  const district = String(reading.district || "Bangkok");
  const location = DISTRICT_LOCATIONS[district] || getFallbackLocation(district);
  const aqi = reading.aqi;
  const level = getLevel(aqi);

  return {
    district,
    displayName: location.label,
    lat: location.lat,
    lng: location.lng,
    aqi,
    level,
    lastReading: reading.last_reading,
  };
}

function formatTime(value) {
  if (!value) {
    return "No timestamp";
  }

  const date = new Date(value);

  if (Number.isNaN(date.getTime())) {
    return "No timestamp";
  }

  return date.toLocaleString(undefined, {
    month: "short",
    day: "numeric",
    hour: "2-digit",
    minute: "2-digit",
  });
}

function escapeHtml(value) {
  return String(value)
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#039;");
}

function createAqiIcon(item) {
  const label = escapeHtml(item.displayName);
  const shortLabel = escapeHtml(item.level.shortLabel);

  return L.divIcon({
    className: "pm25PinRoot",
    iconSize: [112, 68],
    iconAnchor: [25, 56],
    popupAnchor: [0, -48],
    html: `
      <div class="pm25Pin" style="--pin-color: ${item.level.color}">
        <div class="pinNeedle">
          <span>${Math.round(item.aqi)}</span>
        </div>
        <div class="pinLabel">
          <strong>${label}</strong>
          <small>${shortLabel}</small>
        </div>
      </div>
    `,
  });
}

function App() {
  const [readings, setReadings] = useState([]);
  const [status, setStatus] = useState("loading");
  const [error, setError] = useState("");
  const [lastSync, setLastSync] = useState("");

  const pending = useRef(false);
  const controller = useRef(null);
  const [refreshing, setRefreshing] = useState(false);

  async function loadData(signal) {
    if (pending.current || signal.aborted) return true;
    pending.current = true;
    setRefreshing(true);
    setError("");

    try {
      const response = await fetch(API_URL, { cache: "no-store", signal: AbortSignal.any([signal, AbortSignal.timeout(8000)]) });

      if (!response.ok) {
        throw new Error(`API returned ${response.status}`);
      }

      const data = await response.json();

      if (!Array.isArray(data)) throw new Error("Unexpected station response");
      const valid = data.filter((station) =>
        station && typeof station.district === "string" &&
        Number.isFinite(station.aqi) && station.aqi >= 0 && station.aqi <= 500
      );
      if (valid.length > 0) {
        setReadings(valid);
        setStatus("live");
        return true;
      } else {
        setReadings(SAMPLE_DATA);
        setStatus("empty");
        return true;
      }
    } catch {
      if (signal.aborted) return false;
      setReadings(SAMPLE_DATA);
      setStatus("offline");
      setError("The live feed is unavailable. The map shows sample readings.");
      return false;
    } finally {
      if (controller.current?.signal === signal) {
        pending.current = false;
        if (!signal.aborted) {
          setRefreshing(false);
          setLastSync(new Date().toISOString());
        }
      }
    }
  }

  useEffect(() => {
    let timer;
    const subscription = new AbortController();
    controller.current = subscription;

    async function loadAndSchedule() {
      const ok = await loadData(subscription.signal);
      if (!subscription.signal.aborted) {
        timer = window.setTimeout(loadAndSchedule, ok ? REFRESH_INTERVAL_MS : 5000);
      }
    }

    timer = window.setTimeout(loadAndSchedule, 0);
    return () => {
      subscription.abort();
      pending.current = false;
      window.clearTimeout(timer);
    };
  }, []);

  const mapData = useMemo(() => {
    return readings.map(normalizeReading).sort((a, b) => b.aqi - a.aqi);
  }, [readings]);

  const summary = useMemo(() => {
    if (!mapData.length) {
      return {
        average: 0,
        highest: null,
        lowest: null,
        level: getLevel(0),
      };
    }

    const total = mapData.reduce((sum, item) => sum + item.aqi, 0);
    const average = total / mapData.length;

    return {
      average,
      highest: mapData[0],
      lowest: mapData[mapData.length - 1],
      level: getLevel(average),
    };
  }, [mapData]);

  const sampleMode = status === "empty" || status === "offline";
  const average = mapData.length ? summary.average.toFixed(1) : "—";

  const statusText = {
    loading: "Connecting to API",
    live: "Recent WAQI data",
    empty: "Sample data · no recent readings",
    offline: "Sample data · feed unavailable",
  }[status];

  return (
    <main className="airMapApp">
      <MapContainer
        center={[13.7563, 100.5018]}
        zoom={11}
        minZoom={10}
        maxZoom={16}
        zoomControl={false}
        scrollWheelZoom
        className="mapCanvas"
      >
        <TileLayer
          attribution='&copy; <a href="https://www.openstreetmap.org/copyright">OpenStreetMap</a> contributors &copy; <a href="https://carto.com/">CARTO</a>'
          url="https://{s}.basemaps.cartocdn.com/rastertiles/voyager/{z}/{x}/{y}{r}.png"
        />
        <ZoomControl position="bottomright" />

        {mapData.map((item) => (
          <Marker
            key={item.district}
            position={[item.lat, item.lng]}
            icon={createAqiIcon(item)}
          >
            <Popup>
              <div className="popupCard">
                <div className="popupHeader">
                  <span style={{ backgroundColor: item.level.color }}>
                    <PlaceIcon fontSize="small" />
                  </span>
                  <div>
                    <h3>{item.displayName}</h3>
                    <p>{item.district}</p>
                  </div>
                </div>
                <div className="popupValue">
                  <strong>{item.aqi.toFixed(1)}</strong>
                  <span>PM2.5 AQI</span>
                </div>
                <div className="popupBadge" style={{ color: item.level.color }}>
                  {item.level.label}
                </div>
                <p className="popupTime">{sampleMode ? "Illustrative reading" : `Observed ${formatTime(item.lastReading)}`}</p>
              </div>
            </Popup>
          </Marker>
        ))}
      </MapContainer>

      <section className="topStatusBar">
        <div className="brandMark">
          <AirIcon />
        </div>
        <div className="brandCopy">
          <span>Bangkok Air Monitor</span>
          <strong>PM2.5 air quality index</strong>
        </div>
        <div className={`connectionPill ${status}`}>
          <span />
          {statusText}
        </div>
        <div className="statusMetric">
          <small>Average</small>
          <strong>{average}</strong>
        </div>
        <div className="statusMetric">
          <small>Highest reading</small>
          <strong>{summary.highest?.displayName || "-"}</strong>
        </div>
        <button className="iconButton" type="button" onClick={() => { if (controller.current) loadData(controller.current.signal); }} disabled={refreshing} aria-label="Refresh map data">
          <RefreshIcon />
        </button>
      </section>

      <aside className="insightPanel">
        <div className="panelHero" style={{ "--level-color": summary.level.color }}>
          <div>
            <p>Displayed station mean</p>
            <h1>{average}</h1>
            <span>PM2.5 AQI</span>
          </div>
          <div className="airGauge">
            <SpeedIcon />
          </div>
        </div>

        <div className="levelCallout" style={{ borderColor: summary.level.color }}>
          <WarningAmberIcon />
          <div>
            <strong>{mapData.length ? summary.level.label : "No station readings yet"}</strong>
            {sampleMode && <p>Illustrative values for the demo.</p>}
          </div>
        </div>

        <div className="miniGrid">
          <MetricCard label="Stations" value={mapData.length} />
          <MetricCard label="Highest" value={summary.highest ? summary.highest.aqi.toFixed(1) : "-"} />
          <MetricCard label="Lowest" value={summary.lowest ? summary.lowest.aqi.toFixed(1) : "-"} />
        </div>

        {error && <div className="apiNotice">{error}</div>}

        <div className="rankingHeader">
          <div>
            <p>Area ranking</p>
            <h2>Station readings</h2>
          </div>
          <span>Checked {formatTime(lastSync)}</span>
        </div>

        <p className="apiNotice">Live data from <a href="https://aqicn.org/">World Air Quality Index</a>.</p>

        <div className="areaList">
          {mapData.map((item, index) => (
            <article className="areaRow" key={item.district}>
              <span className="rank">{index + 1}</span>
              <span className="qualityDot" style={{ backgroundColor: item.level.color }} />
              <div>
                <strong>{item.displayName}</strong>
                <small>{item.level.shortLabel}</small>
              </div>
              <b>{item.aqi.toFixed(1)}</b>
            </article>
          ))}
        </div>
      </aside>

      <section className="legendStrip">
        {LEVELS.map((level) => (
          <div className="legendItem" key={level.label}>
            <span style={{ backgroundColor: level.color }} />
            <strong>{level.shortLabel}</strong>
          </div>
        ))}
      </section>
    </main>
  );
}

function MetricCard({ label, value }) {
  return (
    <div className="metricCard">
      <span>{label}</span>
      <strong>{value}</strong>
    </div>
  );
}

export default App;
