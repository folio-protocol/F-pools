export function TokenMark({
  label,
  tint,
  size = "md",
}: {
  label: string;
  tint: string;
  size?: "xs" | "sm" | "md" | "lg";
}) {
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
