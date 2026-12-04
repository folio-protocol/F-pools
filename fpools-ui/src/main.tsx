import { Buffer } from "buffer";
(globalThis as typeof globalThis & { Buffer: typeof Buffer }).Buffer = Buffer;

import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import { WagmiProvider } from "wagmi";
import { App } from "./App";
import { wagmiConfig } from "./wagmi";
import "./styles.css";

// Local nodes (Anvil demo / testnet fork) are free to poll: keep marks and balances live.
const localRpc = /127\.0\.0\.1|localhost/.test(import.meta.env.VITE_RPC_URL ?? "");
const queryClient = new QueryClient({
  defaultOptions: { queries: { refetchInterval: localRpc ? 3000 : false } },
});

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    <WagmiProvider config={wagmiConfig}>
      <QueryClientProvider client={queryClient}>
        <App />
      </QueryClientProvider>
    </WagmiProvider>
  </StrictMode>,
);
