import { Actions, URVersion, V4Planner } from "@uniswap/v4-sdk";
import { CommandType, RoutePlanner } from "@uniswap/universal-router-sdk";
import type { Address } from "viem";
import type { buildPoolKey } from "./config";

/**
 * Golden-path FPools buy/sell through Robinhood UR V2.1.1:
 * SETTLE (payerIsUser) → SWAP_EXACT_IN_SINGLE (minHopPriceX36) → TAKE_ALL.
 * SETTLE-before-SWAP is required so the hook's beforeSwap take() finds user funds on the PM.
 */
export function buildV4SwapExecuteArgs(params: {
  poolKey: ReturnType<typeof buildPoolKey>;
  zeroForOne: boolean;
  amountIn: bigint;
  amountOutMinimum: bigint;
  tokenIn: Address;
  tokenOut: Address;
}) {
  const { poolKey, zeroForOne, amountIn, amountOutMinimum, tokenIn, tokenOut } =
    params;

  if (amountIn > 2n ** 128n - 1n) {
    throw new Error("Amount exceeds uint128");
  }

  const v4Planner = new V4Planner();
  v4Planner.addAction(Actions.SETTLE, [tokenIn, amountIn.toString(), true]);
  v4Planner.addAction(
    Actions.SWAP_EXACT_IN_SINGLE,
    [
      {
        poolKey: {
          currency0: poolKey.currency0,
          currency1: poolKey.currency1,
          fee: poolKey.fee,
          tickSpacing: poolKey.tickSpacing,
          hooks: poolKey.hooks,
        },
        zeroForOne,
        amountIn: amountIn.toString(),
        amountOutMinimum: amountOutMinimum.toString(),
        minHopPriceX36: 0,
        hookData: "0x",
      },
    ],
    URVersion.V2_1_1,
  );
  v4Planner.addAction(Actions.TAKE_ALL, [
    tokenOut,
    amountOutMinimum.toString(),
  ]);

  const routePlanner = new RoutePlanner();
  routePlanner.addCommand(CommandType.V4_SWAP, [v4Planner.finalize()]);

  const deadline = BigInt(Math.floor(Date.now() / 1000) + 1200);

  return {
    commands: routePlanner.commands as `0x${string}`,
    inputs: routePlanner.inputs as readonly `0x${string}`[],
    deadline,
  };
}
