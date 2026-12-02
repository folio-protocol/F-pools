/// <reference types="vite/client" />

interface ImportMetaEnv {
  readonly VITE_RPC_URL?: string;
  readonly VITE_CHAIN_ID?: string;
  readonly VITE_LENS?: string;
  readonly VITE_DEMO_HOOK?: string;
  readonly VITE_DEMO_SYNTH?: string;
  readonly VITE_DEMO_FEED?: string;
  readonly VITE_QUOTE?: string;
  readonly VITE_POOL_MANAGER?: string;
  readonly VITE_POSITION_MANAGER?: string;
  readonly VITE_V4_QUOTER?: string;
  readonly VITE_UNIVERSAL_ROUTER?: string;
  readonly VITE_V4_SWAP_ROUTER?: string;
  readonly VITE_SWAP_ROUTER?: string;
}

interface ImportMeta {
  readonly env: ImportMetaEnv;
}
