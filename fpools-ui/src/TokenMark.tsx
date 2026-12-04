/** Folio's own marks (copied from the Folio app's public/stock-logos and coin-logos). */
const LOGOS: Record<string, string> = {
  NVDA: "/logos/NVDA.svg",
  USDG: "/logos/USDG.png",
  $: "/logos/USDG.png",
};

export function TokenMark({
  label,
  tint,
  size = "md",
}: {
  label: string;
  tint: string;
  size?: "xs" | "sm" | "md" | "lg";
}) {
  const logo = LOGOS[label.toUpperCase()];
  if (logo) {
    return (
      <span className={`token-mark token-mark-${size} has-logo`} aria-hidden>
        <img src={logo} alt="" />
      </span>
    );
  }
  return (
    <span
      className={`token-mark token-mark-${size}`}
      style={{ background: tint }}
      aria-hidden
    >
      {label.slice(0, 4)}
    </span>
  );
}
