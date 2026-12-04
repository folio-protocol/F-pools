import { useEffect, useRef } from "react";
import {
  AreaSeries,
  ColorType,
  LineSeries,
  createChart,
  TickMarkType,
  type Time,
  type UTCTimestamp,
} from "lightweight-charts";
import {
  CHART_RANGES,
  type ChartPoint,
  type ChartRange,
} from "./chartData";

function asUtc(points: ChartPoint[]) {
  return points.map((p) => ({
    time: p.time as UTCTimestamp,
    value: p.value,
  }));
}

export function MarkChart({
  mark,
  overlay,
  overlayLabel,
  overlayColor,
  range,
  onRange,
  loading,
  error,
}: {
  mark: ChartPoint[];
  overlay: ChartPoint[];
  overlayLabel: string;
  overlayColor: string;
  range: ChartRange;
  onRange: (range: ChartRange) => void;
  loading: boolean;
  error: boolean;
}) {
  const host = useRef<HTMLDivElement>(null);
  const empty = mark.length < 2 && overlay.length < 2;

  useEffect(() => {
    const el = host.current;
    if (!el || empty) return;

    const chart = createChart(el, {
      autoSize: true,
      layout: {
        background: { type: ColorType.Solid, color: "transparent" },
        textColor: "rgba(18, 16, 16, 0.64)",
        fontFamily: 'Matter, ui-sans-serif, system-ui, sans-serif',
        attributionLogo: false,
      },
      grid: {
        vertLines: { color: "#E8E1D0" },
        horzLines: { color: "#E8E1D0" },
      },
      rightPriceScale: {
        borderVisible: false,
        scaleMargins: { top: 0.16, bottom: 0.08 },
      },
      timeScale: {
        borderVisible: false,
        timeVisible: range === "1H" || range === "1D",
        secondsVisible: range === "1H",
        // Chart times are unix seconds; show them in the viewer's time zone, not UTC.
        tickMarkFormatter: (t: Time, type: TickMarkType) => {
          const d = new Date((t as number) * 1000);
          switch (type) {
            case TickMarkType.Year:
              return String(d.getFullYear());
            case TickMarkType.Month:
              return d.toLocaleDateString(undefined, { month: "short" });
            case TickMarkType.DayOfMonth:
              return String(d.getDate());
            case TickMarkType.TimeWithSeconds:
              return d.toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit", second: "2-digit" });
            default:
              return d.toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit" });
          }
        },
      },
      localization: {
        timeFormatter: (t: Time) => new Date((t as number) * 1000).toLocaleString(),
      },
      crosshair: {
        horzLine: { color: "rgba(18, 16, 16, 0.25)", labelBackgroundColor: "#261108" },
        vertLine: { color: "rgba(18, 16, 16, 0.25)", labelBackgroundColor: "#261108" },
      },
      handleScroll: { mouseWheel: false, pressedMouseMove: true },
      handleScale: { mouseWheel: false, pinch: true },
    });

    const area = chart.addSeries(AreaSeries, {
      // Folio light: ink mark over a soft green wash; the oracle overlay is the sky secondary series.
      lineColor: "#121010",
      topColor: "rgba(131, 203, 117, 0.35)",
      bottomColor: "rgba(131, 203, 117, 0)",
      lineWidth: 2,
      priceLineVisible: false,
      lastValueVisible: mark.length > 0,
      priceFormat: { type: "price", precision: 4, minMove: 0.0001 },
    });
    if (mark.length > 0) area.setData(asUtc(mark));

    if (overlay.length > 0) {
      const line = chart.addSeries(LineSeries, {
        color: overlayColor,
        lineWidth: 3,
        priceLineVisible: false,
        lastValueVisible: true,
        crosshairMarkerVisible: true,
        crosshairMarkerRadius: 5,
        priceFormat: { type: "price", precision: 4, minMove: 0.0001 },
      });
      line.setData(asUtc(overlay));
    }

    chart.timeScale().fitContent();
    return () => chart.remove();
  }, [empty, mark, overlay, overlayColor, range]);

  let hint: string | null = null;
  if (loading && empty) hint = "Loading chart…";
  else if (error && empty) hint = "Could not load chart data.";
  else if (empty) {
    hint = overlayLabel
      ? `No marks in this window. Sync the oracle, or wait for a swap — ${overlayLabel} will overlay when it lands.`
      : "No marks in this window. Sync the oracle or wait for a swap.";
  }

  return (
    <div className="price-chart">
      <div className="chart-ranges" role="tablist" aria-label="Chart range">
        {CHART_RANGES.map((r) => (
          <button
            key={r}
            type="button"
            role="tab"
            aria-selected={range === r}
            className={range === r ? "chart-range is-on" : "chart-range"}
            onClick={() => onRange(r)}
          >
            {r}
          </button>
        ))}
      </div>
      <div className="price-chart-frame" ref={host} />
      {hint && <p className="chart-hint">{hint}</p>}
      {!empty && overlayLabel && overlay.length > 0 && (
        <p className="chart-legend">
          <span>
            <i className="legend-swatch mark" />
            Mark
          </span>
          <span>
            <i
              className="legend-swatch overlay"
              style={{ background: overlayColor }}
            />
            {overlayLabel}
          </span>
        </p>
      )}
    </div>
  );
}
