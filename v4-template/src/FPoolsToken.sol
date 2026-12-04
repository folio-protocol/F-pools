// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {WadMath} from "./WadMath.sol";

/// @notice Fungible synthetic long token. Only the protocol hook may mint or burn.
/// Name and symbol are set at deploy time (e.g. "NVDAx5", "BTCx5", etc.)
///
/// `setMinter` is one-shot: the factory (or deploy script) points it at the hook
/// once. After that the minter cannot rotate, even if ownership is not yet
/// renounced.
///
/// Re-strikes (splits). When a market's mark collapses or runs away, the hook re-strikes it: the
/// mark is reset to the underlying's price and every balance is multiplied by the same factor
/// `k = oldMark / newMark` (below 1 after a wipeout, above 1 after a run-up), so each holder's
/// value `balance * mark` is unchanged. Balances are stored with the epoch they were last written
/// in and converted lazily, in one step, from a running sum of `ln k`:
///   balance = exp(ln raw + cumLnScale[now] - cumLnScale[then])   (rounded down)
/// The product is taken in log space so it keeps full relative precision however deep the split.
/// `exp`/`ln` are accurate to ~1e-18 relative, so balances, `totalSupply` (converted the same way,
/// plus 1 wei) and the hook's `X_trader` track each other to that and a few wei per split; burns
/// saturate at zero and the hook floors `X_trader` at zero, so the drift never blocks an exit. Re-strikes emit `Restrike`, not `Transfer`.
contract FPoolsToken is ERC20, Ownable {
    error NotMinter();
    error MinterAlreadySet();
    error ZeroMinter();
    error InvalidScale();

    uint256 internal constant WAD = 1e18;
    /// @dev One split is bounded far below this (|ln k| < 90).
    int256 internal constant LN_SCALE_MAX = 130e18;
    /// @dev `expWad` overflows at 135.3; a balance's value is bounded by backing, so never reached.
    int256 internal constant LN_RESULT_MAX = 135e18;

    address public minter;

    /// @notice Number of re-strikes so far.
    uint256 public epoch;
    /// @notice Running sum of `ln k` (WAD) through re-strike `e`; `cumLnScale[0] = 0`.
    mapping(uint256 => int256) public cumLnScale;

    mapping(address => uint256) internal _raw;
    mapping(address => uint256) internal _epochOf;
    uint256 internal _supply;
    uint256 internal _supplyEpoch;

    event MinterSet(address indexed minter);
    /// @notice Every balance was multiplied by `exp(lnScale)` (WAD log).
    event Restrike(uint256 indexed epoch, int256 lnScale);

    constructor(string memory name_, string memory symbol_) ERC20(name_, symbol_) Ownable(msg.sender) {}

    function setMinter(address next) external onlyOwner {
        if (minter != address(0)) revert MinterAlreadySet();
        if (next == address(0)) revert ZeroMinter();
        minter = next;
        emit MinterSet(next);
    }

    function mint(address to, uint256 amount) external {
        if (msg.sender != minter) revert NotMinter();
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external {
        if (msg.sender != minter) revert NotMinter();
        _burn(from, amount);
    }

    /// @notice Multiply every balance by `exp(lnScale)` (`lnScale` a WAD log, nonzero). Minter only.
    function restrike(int256 lnScale) external {
        if (msg.sender != minter) revert NotMinter();
        if (lnScale == 0 || lnScale > LN_SCALE_MAX || lnScale < -LN_SCALE_MAX) revert InvalidScale();
        uint256 e = epoch + 1;
        epoch = e;
        cumLnScale[e] = cumLnScale[e - 1] + lnScale;
        emit Restrike(e, lnScale);
    }

    // ─── balances ───────────────────────────────────────────────────

    /// @notice Converted like a balance (one step from the epoch it was last written in), but
    /// rounded up, so it tracks the sum of balances to rounding.
    function totalSupply() public view override returns (uint256) {
        return _scaledUp(_supply, _supplyEpoch);
    }

    function balanceOf(address account) public view override returns (uint256) {
        return _scaled(_raw[account], _epochOf[account]);
    }

    /// @dev All mints, burns and transfers come through here (OZ ERC20 v5). Both sides are
    /// brought to the current epoch first, then moved exactly like the OZ implementation.
    function _update(address from, address to, uint256 value) internal override {
        uint256 supply_ = _supply;
        if (_supplyEpoch != epoch) {
            supply_ = _scaledUp(supply_, _supplyEpoch);
            _supplyEpoch = epoch;
        }
        if (from == address(0)) {
            supply_ += value;
        } else {
            uint256 fromBalance = _settle(from);
            if (fromBalance < value) revert ERC20InsufficientBalance(from, fromBalance, value);
            unchecked {
                _raw[from] = fromBalance - value;
            }
        }

        if (to == address(0)) {
            // Saturating: after splits the supply tracks the balances to rounding, not to the wei.
            supply_ = value >= supply_ ? 0 : supply_ - value;
        } else {
            uint256 toBalance = _settle(to);
            _raw[to] = toBalance + value;
        }

        _supply = supply_;
        emit Transfer(from, to, value);
    }

    /// @dev Write `account`'s balance in the current epoch; returns it.
    function _settle(address account) internal returns (uint256 bal) {
        uint256 e = epoch;
        uint256 from = _epochOf[account];
        bal = _raw[account];
        if (from != e) {
            bal = _scaled(bal, from);
            _raw[account] = bal;
            _epochOf[account] = e;
        }
    }

    function _scaledUp(uint256 amt, uint256 fromEpoch) internal view returns (uint256) {
        if (fromEpoch == epoch || amt == 0) return amt;
        return _exp(amt, fromEpoch) + 1;
    }

    function _scaled(uint256 bal, uint256 fromEpoch) internal view returns (uint256) {
        if (fromEpoch == epoch || bal == 0) return bal;
        return _exp(bal, fromEpoch);
    }

    /// @dev `amt * exp(cumLnScale[now] - cumLnScale[fromEpoch])` as `exp(ln amt + d)`; 0 below 1 wei.
    function _exp(uint256 amt, uint256 fromEpoch) private view returns (uint256) {
        int256 l = WadMath.lnWad(int256(amt)) + cumLnScale[epoch] - cumLnScale[fromEpoch];
        if (l > LN_RESULT_MAX) l = LN_RESULT_MAX;
        return uint256(WadMath.expWad(l));
    }
}
