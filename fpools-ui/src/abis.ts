export const erc20Abi = [
  {
    type: "function",
    name: "approve",
    inputs: [
      { name: "spender", type: "address" },
      { name: "amount", type: "uint256" },
    ],
    outputs: [{ type: "bool" }],
    stateMutability: "nonpayable",
  },
  {
    type: "function",
    name: "allowance",
    inputs: [
      { name: "owner", type: "address" },
      { name: "spender", type: "address" },
    ],
    outputs: [{ type: "uint256" }],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "balanceOf",
    inputs: [{ name: "account", type: "address" }],
    outputs: [{ type: "uint256" }],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "decimals",
    inputs: [],
    outputs: [{ type: "uint8" }],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "symbol",
    inputs: [],
    outputs: [{ type: "string" }],
    stateMutability: "view",
  },
] as const;

export const fPoolsHookAbi = [
  {
    type: "function",
    name: "oracle",
    inputs: [],
    outputs: [{ type: "address" }],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "risk",
    inputs: [],
    outputs: [{ type: "address" }],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "poolHealth",
    inputs: [],
    outputs: [
      { name: "price", type: "uint256" },
      { name: "lev", type: "uint256" },
      { name: "lpEq", type: "uint256" },
      { name: "claim", type: "uint256" },
      { name: "capacity", type: "uint256" },
      { name: "paused", type: "bool" },
    ],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "previewBuy",
    inputs: [{ name: "quoteIn", type: "uint256" }],
    outputs: [{ name: "synthOut", type: "uint256" }],
    stateMutability: "view",
  },
  // Fee views (fee-enabled hooks only; V1 zero-fee hooks revert on these)
  {
    type: "function",
    name: "swapFeeBps",
    inputs: [],
    outputs: [{ type: "uint16" }],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "protocolFeeBps",
    inputs: [],
    outputs: [{ type: "uint16" }],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "mintFeeBps",
    inputs: [],
    outputs: [{ type: "uint16" }],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "redeemFeeBps",
    inputs: [],
    outputs: [{ type: "uint16" }],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "previewSell",
    inputs: [{ name: "synthIn", type: "uint256" }],
    outputs: [{ name: "quoteOut", type: "uint256" }],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "previewBuyImpact",
    inputs: [{ name: "quoteIn", type: "uint256" }],
    outputs: [
      { name: "synthOut", type: "uint256" },
      { name: "capacityAfter", type: "uint256" },
    ],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "addBacking",
    inputs: [{ name: "quoteIn", type: "uint256" }],
    outputs: [{ name: "shares", type: "uint256" }],
    stateMutability: "nonpayable",
  },
  {
    type: "function",
    name: "removeBacking",
    inputs: [{ name: "shares", type: "uint256" }],
    outputs: [{ name: "quoteOut", type: "uint256" }],
    stateMutability: "nonpayable",
  },
  {
    type: "function",
    name: "previewRemoveBacking",
    inputs: [{ name: "shares", type: "uint256" }],
    outputs: [{ name: "quoteOut", type: "uint256" }],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "lpShares",
    inputs: [{ name: "", type: "address" }],
    outputs: [{ type: "uint256" }],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "sync",
    inputs: [],
    outputs: [],
    stateMutability: "nonpayable",
  },
] as const;

export const riskManagerAbi = [
  {
    type: "function",
    name: "lastOraclePrice",
    inputs: [],
    outputs: [{ type: "uint256" }],
    stateMutability: "view",
  },
  {
    type: "event",
    name: "Marked",
    inputs: [
      { name: "pOracle", type: "uint256", indexed: false },
      { name: "pTarget", type: "uint256", indexed: false },
      { name: "leverage", type: "uint256", indexed: false },
      { name: "shortWiped", type: "bool", indexed: false },
    ],
  },
] as const;

export const aggregatorV3Abi = [
  {
    type: "function",
    name: "decimals",
    inputs: [],
    outputs: [{ type: "uint8" }],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "latestRoundData",
    inputs: [],
    outputs: [
      { name: "roundId", type: "uint80" },
      { name: "answer", type: "int256" },
      { name: "startedAt", type: "uint256" },
      { name: "updatedAt", type: "uint256" },
      { name: "answeredInRound", type: "uint80" },
    ],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "getRoundData",
    inputs: [{ name: "roundId", type: "uint80" }],
    outputs: [
      { name: "roundId", type: "uint80" },
      { name: "answer", type: "int256" },
      { name: "startedAt", type: "uint256" },
      { name: "updatedAt", type: "uint256" },
      { name: "answeredInRound", type: "uint80" },
    ],
    stateMutability: "view",
  },
] as const;

export const uniswapV3PoolAbi = [
  {
    type: "function",
    name: "token0",
    inputs: [],
    outputs: [{ type: "address" }],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "token1",
    inputs: [],
    outputs: [{ type: "address" }],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "slot0",
    inputs: [],
    outputs: [
      { name: "sqrtPriceX96", type: "uint160" },
      { name: "tick", type: "int24" },
      { name: "observationIndex", type: "uint16" },
      { name: "observationCardinality", type: "uint16" },
      { name: "observationCardinalityNext", type: "uint16" },
      { name: "feeProtocol", type: "uint8" },
      { name: "unlocked", type: "bool" },
    ],
    stateMutability: "view",
  },
  {
    type: "event",
    name: "Swap",
    inputs: [
      { name: "sender", type: "address", indexed: true },
      { name: "recipient", type: "address", indexed: true },
      { name: "amount0", type: "int256", indexed: false },
      { name: "amount1", type: "int256", indexed: false },
      { name: "sqrtPriceX96", type: "uint160", indexed: false },
      { name: "liquidity", type: "uint128", indexed: false },
      { name: "tick", type: "int24", indexed: false },
    ],
  },
] as const;

/** hookmate single-pool router (FPools tests / Robinhood deploy script) */
export const v4SwapRouterAbi = [
  {
    type: "function",
    name: "swapExactTokensForTokens",
    inputs: [
      { name: "amountIn", type: "uint256" },
      { name: "amountOutMin", type: "uint256" },
      { name: "zeroForOne", type: "bool" },
      {
        name: "poolKey",
        type: "tuple",
        components: [
          { name: "currency0", type: "address" },
          { name: "currency1", type: "address" },
          { name: "fee", type: "uint24" },
          { name: "tickSpacing", type: "int24" },
          { name: "hooks", type: "address" },
        ],
      },
      { name: "hookData", type: "bytes" },
      { name: "receiver", type: "address" },
      { name: "deadline", type: "uint256" },
    ],
    outputs: [{ name: "delta", type: "int256" }],
    stateMutability: "payable",
  },
] as const;

export const universalRouterAbi = [
  {
    type: "function",
    name: "execute",
    inputs: [
      { name: "commands", type: "bytes" },
      { name: "inputs", type: "bytes[]" },
      { name: "deadline", type: "uint256" },
    ],
    outputs: [],
    stateMutability: "payable",
  },
] as const;

export const permit2Abi = [
  {
    type: "function",
    name: "approve",
    inputs: [
      { name: "token", type: "address" },
      { name: "spender", type: "address" },
      { name: "amount", type: "uint160" },
      { name: "expiration", type: "uint48" },
    ],
    outputs: [],
    stateMutability: "nonpayable",
  },
  {
    type: "function",
    name: "allowance",
    inputs: [
      { name: "owner", type: "address" },
      { name: "token", type: "address" },
      { name: "spender", type: "address" },
    ],
    outputs: [
      { name: "amount", type: "uint160" },
      { name: "expiration", type: "uint48" },
      { name: "nonce", type: "uint48" },
    ],
    stateMutability: "view",
  },
] as const;

export const v4QuoterAbi = [
  {
    type: "function",
    name: "quoteExactInputSingle",
    inputs: [
      {
        name: "params",
        type: "tuple",
        components: [
          {
            name: "poolKey",
            type: "tuple",
            components: [
              { name: "currency0", type: "address" },
              { name: "currency1", type: "address" },
              { name: "fee", type: "uint24" },
              { name: "tickSpacing", type: "int24" },
              { name: "hooks", type: "address" },
            ],
          },
          { name: "zeroForOne", type: "bool" },
          { name: "exactAmount", type: "uint128" },
          { name: "hookData", type: "bytes" },
        ],
      },
    ],
    outputs: [
      { name: "amountOut", type: "uint256" },
      { name: "gasEstimate", type: "uint256" },
    ],
    stateMutability: "nonpayable",
  },
] as const;

export const fPoolsFactoryAbi = [
  {
    type: "function",
    name: "poolCount",
    inputs: [],
    outputs: [{ type: "uint256" }],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "pools",
    inputs: [{ type: "uint256" }],
    outputs: [
      { name: "hook", type: "address" },
      { name: "synth", type: "address" },
      { name: "oracle", type: "address" },
      { name: "risk", type: "address" },
      { name: "creator", type: "address" },
      { name: "oracleKind", type: "uint8" },
      { name: "chainlinkFeed", type: "address" },
      { name: "twapPool", type: "address" },
      { name: "name", type: "string" },
      { name: "symbol", type: "string" },
      { name: "underlying", type: "string" },
    ],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "mineStock",
    inputs: [
      {
        name: "p",
        type: "tuple",
        components: [
          { name: "name", type: "string" },
          { name: "symbol", type: "string" },
          { name: "underlying", type: "string" },
          { name: "chainlinkFeed", type: "address" },
          { name: "tokenForPauseCheck", type: "address" },
          { name: "sequencerFeed", type: "address" },
          { name: "maxStaleness", type: "uint256" },
          { name: "hookOwner", type: "address" },
          { name: "maxLeverage", type: "uint256" },
        ],
      },
      { name: "synthSalt", type: "bytes32" },
      { name: "oracleSalt", type: "bytes32" },
      { name: "riskSalt", type: "bytes32" },
    ],
    outputs: [
      { name: "hookSalt", type: "bytes32" },
      { name: "hook", type: "address" },
      { name: "synth", type: "address" },
      { name: "oracle", type: "address" },
      { name: "risk", type: "address" },
    ],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "mineCrypto",
    inputs: [
      {
        name: "p",
        type: "tuple",
        components: [
          { name: "name", type: "string" },
          { name: "symbol", type: "string" },
          { name: "underlying", type: "string" },
          { name: "twapPool", type: "address" },
          { name: "underlyingToken", type: "address" },
          { name: "twapWindow", type: "uint32" },
          { name: "minLiquidity", type: "uint128" },
          { name: "hookOwner", type: "address" },
          { name: "maxLeverage", type: "uint256" },
        ],
      },
      { name: "synthSalt", type: "bytes32" },
      { name: "oracleSalt", type: "bytes32" },
      { name: "riskSalt", type: "bytes32" },
    ],
    outputs: [
      { name: "hookSalt", type: "bytes32" },
      { name: "hook", type: "address" },
      { name: "synth", type: "address" },
      { name: "oracle", type: "address" },
      { name: "risk", type: "address" },
    ],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "createStock",
    inputs: [
      {
        name: "p",
        type: "tuple",
        components: [
          { name: "name", type: "string" },
          { name: "symbol", type: "string" },
          { name: "underlying", type: "string" },
          { name: "chainlinkFeed", type: "address" },
          { name: "tokenForPauseCheck", type: "address" },
          { name: "sequencerFeed", type: "address" },
          { name: "maxStaleness", type: "uint256" },
          { name: "hookOwner", type: "address" },
          { name: "maxLeverage", type: "uint256" },
        ],
      },
      {
        name: "salts",
        type: "tuple",
        components: [
          { name: "synth", type: "bytes32" },
          { name: "oracle", type: "bytes32" },
          { name: "risk", type: "bytes32" },
          { name: "hook", type: "bytes32" },
        ],
      },
    ],
    outputs: [{ name: "hook", type: "address" }],
    stateMutability: "nonpayable",
  },
  {
    type: "function",
    name: "createCrypto",
    inputs: [
      {
        name: "p",
        type: "tuple",
        components: [
          { name: "name", type: "string" },
          { name: "symbol", type: "string" },
          { name: "underlying", type: "string" },
          { name: "twapPool", type: "address" },
          { name: "underlyingToken", type: "address" },
          { name: "twapWindow", type: "uint32" },
          { name: "minLiquidity", type: "uint128" },
          { name: "hookOwner", type: "address" },
          { name: "maxLeverage", type: "uint256" },
        ],
      },
      {
        name: "salts",
        type: "tuple",
        components: [
          { name: "synth", type: "bytes32" },
          { name: "oracle", type: "bytes32" },
          { name: "risk", type: "bytes32" },
          { name: "hook", type: "bytes32" },
        ],
      },
    ],
    outputs: [{ name: "hook", type: "address" }],
    stateMutability: "nonpayable",
  },
] as const;

/** FPoolsLens: read-only views over a hook (HEAD moved previews/health off the hook). */
export const fPoolsLensAbi = [
  {
    type: "function",
    name: "poolHealth",
    inputs: [{ name: "hook", type: "address" }],
    outputs: [
      { name: "price", type: "uint256" },
      { name: "lev", type: "uint256" },
      { name: "lpEq", type: "uint256" },
      { name: "claim", type: "uint256" },
      { name: "dormant", type: "bool" },
    ],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "previewBuy",
    inputs: [
      { name: "hook", type: "address" },
      { name: "quoteIn", type: "uint256" },
    ],
    outputs: [{ name: "synthOut", type: "uint256" }],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "previewSell",
    inputs: [
      { name: "hook", type: "address" },
      { name: "synthIn", type: "uint256" },
    ],
    outputs: [{ name: "quoteOut", type: "uint256" }],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "previewBuyImpact",
    inputs: [
      { name: "hook", type: "address" },
      { name: "quoteIn", type: "uint256" },
    ],
    outputs: [
      { name: "synthOut", type: "uint256" },
      { name: "longShareAfterBps", type: "uint256" },
      { name: "feeBpsPaid", type: "uint256" },
    ],
    stateMutability: "view",
  },
  {
    type: "function",
    name: "previewRemoveBacking",
    inputs: [
      { name: "hook", type: "address" },
      { name: "shares", type: "uint256" },
    ],
    outputs: [{ name: "quoteOut", type: "uint256" }],
    stateMutability: "view",
  },
] as const;
