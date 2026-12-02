import { useEffect, useRef } from "react";
import {
  AreaSeries,
  ColorType,
  LineSeries,
  createChart,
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
        textColor: "#1111118c",
        fontFamily: 'Inter, ui-sans-serif, system-ui, sans-serif',
        attributionLogo: false,
      },
      grid: {
        vertLines: { color: "#11111112" },
        horzLines: { color: "#11111112" },
      },
      rightPriceScale: {
        borderVisible: false,
        scaleMargins: { top: 0.16, bottom: 0.08 },
      },
      timeScale: {
        borderVisible: false,
        timeVisible: range === "1H" || range === "1D",
        secondsVisible: range === "1H",
      },
      crosshair: {
        horzLine: { color: "#11111133", labelBackgroundColor: "#0a0b09" },
        vertLine: { color: "#11111133", labelBackgroundColor: "#0a0b09" },
      },
      handleScroll: { mouseWheel: false, pressedMouseMove: true },
      handleScale: { mouseWheel: false, pinch: true },
    });

    const area = chart.addSeries(AreaSeries, {
      lineColor: "#0a0b09",
      topColor: "rgba(92, 223, 134, 0.45)",
      bottomColor: "rgba(92, 223, 134, 0.02)",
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
