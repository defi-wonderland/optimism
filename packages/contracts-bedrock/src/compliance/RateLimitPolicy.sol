// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

// Contracts
import { Ownable } from "@openzeppelin/contracts-v5/access/Ownable.sol";
import { Ownable2Step } from "@openzeppelin/contracts-v5/access/Ownable2Step.sol";

// Libraries
import { BridgeHookDecoder } from "src/libraries/BridgeHookDecoder.sol";
import { BridgeHookTypes } from "src/libraries/BridgeHookTypes.sol";

// Interfaces
import { IComplianceModule } from "interfaces/compliance/IComplianceModule.sol";
import { IPolicy } from "interfaces/compliance/IPolicy.sol";
import { ISemver } from "interfaces/universal/ISemver.sol";

/// @title RateLimitPolicy
/// @notice A ComplianceModule policy that limits how much of each listed asset can be withdrawn
///         to L1, with the xERC20 rate limit: what a withdrawal uses comes back linearly over one
///         period, and every asset shares that period. A withdrawal larger than what is available
///         reverts, so it stays finalizable and goes through once enough has come back. Unlisted
///         assets and deposits pass. The policy never holds an item.
contract RateLimitPolicy is Ownable2Step, ISemver {
    /// @notice A listed asset's limit.
    /// @custom:field max       Most that can be withdrawn over one period. Zero means not listed.
    /// @custom:field used      Amount withdrawn that has not come back yet, as of updatedAt.
    /// @custom:field updatedAt When used was last written.
    struct Limit {
        uint104 max;
        uint104 used;
        uint48 updatedAt;
    }

    /// @notice Semantic version.
    /// @custom:semver 1.0.0
    string public constant version = "1.0.0";

    /// @notice The key ETH is listed under.
    address internal constant ETH = address(0);

    /// @notice The module this policy screens for.
    // nosemgrep: sol-safety-no-immutable-variables
    IComplianceModule internal immutable MODULE;

    /// @notice Time a withdrawal's amount takes to come back in full. The same for every asset.
    // nosemgrep: sol-safety-no-immutable-variables
    uint256 internal immutable PERIOD;

    /// @notice Limit of each listed asset: an L1 token, or address(0) for ETH.
    mapping(address asset => Limit) internal _limits;

    /// @notice Thrown when a withdrawal is larger than what its asset has available.
    error RateLimitPolicy_LimitExceeded(address asset, uint256 amount, uint256 available);

    /// @notice Thrown when the caller is not the module.
    error RateLimitPolicy_Unauthorized();

    /// @notice Thrown when the module asks to release an item. This policy never holds one.
    error RateLimitPolicy_NoHeldItems();

    /// @notice Thrown when the module address is zero.
    error RateLimitPolicy_ZeroAddress();

    /// @notice Thrown when the period is zero.
    error RateLimitPolicy_ZeroPeriod();

    /// @notice Thrown when the initial assets and maximums differ in length.
    error RateLimitPolicy_LengthMismatch();

    /// @notice Thrown when any caller tries to renounce ownership.
    error RateLimitPolicy_OwnershipNotRenounceable();

    /// @notice Emitted when an asset's limit is set.
    /// @param asset The L1 token, or address(0) for ETH.
    /// @param max   The new maximum. Zero unlists the asset.
    event LimitSet(address indexed asset, uint256 max);

    /// @param _module The module this policy serves.
    /// @param _owner  The address that sets limits.
    /// @param _period Time a withdrawal's amount takes to come back in full.
    /// @param _assets Assets listed from the start: L1 tokens, or address(0) for ETH.
    /// @param _maxes  Maximum of each asset in `_assets`, in the same order.
    constructor(
        IComplianceModule _module,
        address _owner,
        uint256 _period,
        address[] memory _assets,
        uint104[] memory _maxes
    )
        Ownable(_owner)
    {
        if (address(_module) == address(0)) revert RateLimitPolicy_ZeroAddress();
        if (_period == 0) revert RateLimitPolicy_ZeroPeriod();
        if (_assets.length != _maxes.length) revert RateLimitPolicy_LengthMismatch();

        MODULE = _module;
        PERIOD = _period;

        // Nothing has been withdrawn yet, so nothing is in use.
        for (uint256 i = 0; i < _assets.length; i++) {
            _setLimit(_assets[i], _maxes[i], 0);
        }
    }

    /// @notice Returns the module this policy serves.
    function module() external view returns (address module_) {
        module_ = address(MODULE);
    }

    /// @notice Returns the time a withdrawal's amount takes to come back in full.
    function period() external view returns (uint256 period_) {
        period_ = PERIOD;
    }

    /// @notice Returns an asset's limit as last written.
    /// @param _asset The L1 token, or address(0) for ETH.
    function limits(address _asset) external view returns (Limit memory limit_) {
        limit_ = _limits[_asset];
    }

    /// @notice Returns how much of an asset can be withdrawn now. The maximum uint256 if the asset
    ///         is not listed.
    /// @param _asset The L1 token, or address(0) for ETH.
    function available(address _asset) external view returns (uint256 available_) {
        Limit memory limit = _limits[_asset];
        if (limit.max == 0) return type(uint256).max;
        available_ = limit.max - _usedNow(limit);
    }

    /// @notice Screens a deposit. Always passes. Only the module can call.
    /// @return pass_ Always true.
    function screenDeposit(BridgeHookTypes.Item calldata, IPolicy.Parties calldata) external view returns (bool pass_) {
        _assertOnlyModule();
        pass_ = true;
    }

    /// @notice Screens a withdrawal at finalization. Uses its amount from its asset's limit, and
    ///         reverts if that is more than is available. Only the module can call.
    /// @param _item The withdrawal item.
    /// @return pass_ Always true.
    function screenWithdrawal(
        BridgeHookTypes.Item calldata _item,
        IPolicy.Parties calldata,
        uint64,
        uint256
    )
        external
        returns (bool pass_)
    {
        _assertOnlyModule();
        pass_ = true;

        address asset = ETH;
        uint256 amount = _item.ethAmount;
        address l2Token;
        if (_item.asset == BridgeHookTypes.Asset.ERC20) {
            (, bytes memory message) = BridgeHookDecoder.extractTokenMessage(_item);
            (, asset, l2Token, amount) = BridgeHookDecoder.decodeTokenTransfer(_item.direction, message);
        }

        Limit memory limit = _limits[asset];
        if (limit.max == 0 || amount == 0) return pass_;

        // Anyone can send a withdrawal from L2 that names a listed L1 token through an L2 token of
        // their own. The bridge never pays it, because it holds no escrow for that pair, so
        // counting it would let anyone use up the limit for free.
        if (_item.asset == BridgeHookTypes.Asset.ERC20 && MODULE.bridge().deposits(asset, l2Token) < amount) {
            return pass_;
        }

        uint256 used = _usedNow(limit);
        uint256 available_ = limit.max - used;
        if (amount > available_) revert RateLimitPolicy_LimitExceeded(asset, amount, available_);

        _limits[asset] = Limit({ max: limit.max, used: uint104(used + amount), updatedAt: uint48(block.timestamp) });
    }

    /// @notice Reverts. This policy never holds an item, so the module has nothing to release.
    ///         Only the module can call.
    function screenRelease(
        BridgeHookTypes.Item calldata,
        IPolicy.Parties calldata,
        uint64
    )
        external
        view
        returns (bool)
    {
        _assertOnlyModule();
        revert RateLimitPolicy_NoHeldItems();
    }

    /// @notice Sets an asset's limit. Only the owner can call. Keeps what is in use, as xERC20
    ///         does: raising the limit adds the difference to what is available, and lowering it
    ///         takes the difference away, down to zero. Only list tokens the L1 bridge escrows. A
    ///         token the bridge mints on L1, native to L2, has no escrow and is never counted.
    /// @param _asset The L1 token, or address(0) for ETH.
    /// @param _max   Most that can be withdrawn over one period. Zero unlists the asset.
    function setLimit(address _asset, uint104 _max) external onlyOwner {
        _setLimit(_asset, _max, _usedNow(_limits[_asset]));
    }

    /// @notice Prevents renunciation so the owner can always change the limits.
    function renounceOwnership() public pure override {
        revert RateLimitPolicy_OwnershipNotRenounceable();
    }

    /// @notice Writes an asset's limit. Zero unlists the asset.
    /// @param _asset The L1 token, or address(0) for ETH.
    /// @param _max   Most that can be withdrawn over one period.
    /// @param _used  Amount in use now. Capped at the new maximum.
    function _setLimit(address _asset, uint104 _max, uint256 _used) internal {
        if (_max == 0) {
            delete _limits[_asset];
        } else {
            _limits[_asset] =
                Limit({ max: _max, used: uint104(_used < _max ? _used : _max), updatedAt: uint48(block.timestamp) });
        }
        emit LimitSet(_asset, _max);
    }

    /// @notice Returns a limit's used amount now, after what has come back since updatedAt.
    /// @param _limit The limit.
    /// @return used_ The used amount.
    function _usedNow(Limit memory _limit) internal view returns (uint256 used_) {
        uint256 elapsed = block.timestamp - _limit.updatedAt;
        if (elapsed >= PERIOD) return 0;

        uint256 back = uint256(_limit.max) * elapsed / PERIOD;
        used_ = back >= _limit.used ? 0 : _limit.used - back;
    }

    /// @notice Reverts unless the caller is the module.
    function _assertOnlyModule() internal view {
        if (msg.sender != address(MODULE)) revert RateLimitPolicy_Unauthorized();
    }
}
