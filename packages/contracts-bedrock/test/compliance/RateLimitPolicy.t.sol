// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

// Testing
import { Test } from "test/setup/Test.sol";

// Scripts
import { DeployUtils } from "scripts/libraries/DeployUtils.sol";

// Libraries
import { BridgeHookTypes } from "src/libraries/BridgeHookTypes.sol";
import { Predeploys } from "src/libraries/Predeploys.sol";

// Interfaces
import { IComplianceModule } from "interfaces/compliance/IComplianceModule.sol";
import { IPolicy } from "interfaces/compliance/IPolicy.sol";
import { IRateLimitPolicy } from "interfaces/compliance/IRateLimitPolicy.sol";
import { ICrossDomainMessenger } from "interfaces/universal/ICrossDomainMessenger.sol";
import { IStandardBridge } from "interfaces/universal/IStandardBridge.sol";

/// @title RateLimitPolicy_Module_Harness
/// @notice Stands in for the module and the L1StandardBridge. The policy reads the bridge from the
///         module, and the bridge's escrow for a token pair.
contract RateLimitPolicy_Module_Harness {
    /// @notice The bridge's escrow for each L1 token and L2 token.
    mapping(address => mapping(address => uint256)) public deposits;

    /// @notice The module's bridge, which is this contract.
    function bridge() external view returns (address) {
        return address(this);
    }

    /// @notice Sets the bridge's escrow for a token pair.
    function setDeposits(address _l1Token, address _l2Token, uint256 _amount) external {
        deposits[_l1Token][_l2Token] = _amount;
    }
}

/// @title RateLimitPolicy_TestInit
/// @notice Deploys the policy with a harness that stands in for the module and the bridge, and
///         lists ETH and one token.
abstract contract RateLimitPolicy_TestInit is Test {
    event LimitSet(address indexed asset, uint256 max);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    address internal constant ETH = address(0);
    uint256 internal constant PERIOD = 1 days;
    uint104 internal constant ETH_MAX = 10 ether;
    uint104 internal constant TOKEN_MAX = 1_000 ether;

    address internal owner = makeAddr("owner");
    address internal stranger = makeAddr("stranger");
    address internal l2Sender = makeAddr("l2Sender");
    address internal recipient = makeAddr("recipient");
    address internal l1Messenger = makeAddr("l1Messenger");
    address internal l1Token = makeAddr("l1Token");
    address internal l2Token = makeAddr("l2Token");

    RateLimitPolicy_Module_Harness internal harness;
    IRateLimitPolicy internal policy;

    function setUp() public virtual {
        harness = new RateLimitPolicy_Module_Harness();
        (address[] memory assets, uint104[] memory maxes) = _initialLimits();
        policy = _deploy(IComplianceModule(address(harness)), owner, PERIOD, assets, maxes);
    }

    function _deploy(
        IComplianceModule _module,
        address _owner,
        uint256 _period,
        address[] memory _assets,
        uint104[] memory _maxes
    )
        internal
        returns (IRateLimitPolicy policy_)
    {
        policy_ = IRateLimitPolicy(
            DeployUtils.create1({
                _name: "RateLimitPolicy",
                _args: DeployUtils.encodeConstructor(
                    abi.encodeCall(IRateLimitPolicy.__constructor__, (_module, _owner, _period, _assets, _maxes))
                )
            })
        );
    }

    /// @notice ETH and the token, each with its maximum.
    function _initialLimits() internal view returns (address[] memory assets_, uint104[] memory maxes_) {
        assets_ = new address[](2);
        assets_[0] = ETH;
        assets_[1] = l1Token;
        maxes_ = new uint104[](2);
        maxes_[0] = ETH_MAX;
        maxes_[1] = TOKEN_MAX;
    }

    /// @notice The item the Portal builds for an ETH withdrawal.
    function _ethItem(uint256 _amount) internal view returns (BridgeHookTypes.Item memory item_) {
        item_.direction = BridgeHookTypes.Direction.Withdrawal;
        item_.from = l2Sender;
        item_.to = recipient;
        item_.ethAmount = _amount;
    }

    /// @notice The item the Portal builds for a token withdrawal between the standard bridges.
    function _tokenItem(
        address _l1Token,
        address _l2Token,
        uint256 _amount
    )
        internal
        view
        returns (BridgeHookTypes.Item memory item_)
    {
        bytes memory message = abi.encodeCall(
            IStandardBridge.finalizeBridgeERC20, (_l1Token, _l2Token, l2Sender, recipient, _amount, hex"")
        );
        item_.direction = BridgeHookTypes.Direction.Withdrawal;
        item_.asset = BridgeHookTypes.Asset.ERC20;
        item_.from = Predeploys.L2_CROSS_DOMAIN_MESSENGER;
        item_.to = l1Messenger;
        item_.data = abi.encodeCall(
            ICrossDomainMessenger.relayMessage,
            (0, Predeploys.L2_STANDARD_BRIDGE, address(harness), 0, 200_000, message)
        );
    }

    /// @notice Screens a withdrawal as the module.
    function _screen(BridgeHookTypes.Item memory _item) internal {
        vm.prank(address(harness));
        policy.screenWithdrawal(_item, _parties(), 0, 0);
    }

    function _parties() internal pure returns (IPolicy.Parties memory parties_) { }
}

/// @title RateLimitPolicy_Constructor_Test
/// @notice Tests the constructor of the `RateLimitPolicy` contract.
contract RateLimitPolicy_Constructor_Test is RateLimitPolicy_TestInit {
    /// @notice Tests that the constructor sets the module, the owner and the period, and lists
    ///         the initial assets with their whole maximum available.
    function test_constructor_succeeds() external {
        (address[] memory assets, uint104[] memory maxes) = _initialLimits();
        address expected = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));

        vm.expectEmit(expected);
        emit OwnershipTransferred(address(0), owner);
        vm.expectEmit(expected);
        emit LimitSet(ETH, ETH_MAX);
        vm.expectEmit(expected);
        emit LimitSet(l1Token, TOKEN_MAX);

        IRateLimitPolicy deployed = _deploy(IComplianceModule(address(harness)), owner, PERIOD, assets, maxes);

        assertEq(address(deployed), expected);
        assertEq(deployed.module(), address(harness));
        assertEq(deployed.owner(), owner);
        assertEq(deployed.period(), PERIOD);

        IRateLimitPolicy.Limit memory limit = deployed.limits(l1Token);
        assertEq(limit.max, TOKEN_MAX);
        assertEq(limit.used, 0);
        assertEq(limit.updatedAt, block.timestamp);
        assertEq(deployed.available(ETH), ETH_MAX);
        assertEq(deployed.available(l1Token), TOKEN_MAX);
        assertEq(deployed.available(l2Token), type(uint256).max);
    }

    /// @notice Tests that the constructor reverts when the module is the zero address.
    function test_constructor_zeroModule_reverts() external {
        vm.expectRevert(IRateLimitPolicy.RateLimitPolicy_ZeroAddress.selector);
        _deploy(IComplianceModule(address(0)), owner, PERIOD, new address[](0), new uint104[](0));
    }

    /// @notice Tests that the constructor reverts when the owner is the zero address.
    function test_constructor_zeroOwner_reverts() external {
        vm.expectRevert(bytes.concat(IRateLimitPolicy.OwnableInvalidOwner.selector, abi.encode(address(0))));
        _deploy(IComplianceModule(address(harness)), address(0), PERIOD, new address[](0), new uint104[](0));
    }

    /// @notice Tests that the constructor reverts when the period is zero.
    function test_constructor_zeroPeriod_reverts() external {
        vm.expectRevert(IRateLimitPolicy.RateLimitPolicy_ZeroPeriod.selector);
        _deploy(IComplianceModule(address(harness)), owner, 0, new address[](0), new uint104[](0));
    }

    /// @notice Tests that the constructor reverts when the initial assets and maximums differ in
    ///         length.
    function test_constructor_lengthMismatch_reverts() external {
        vm.expectRevert(IRateLimitPolicy.RateLimitPolicy_LengthMismatch.selector);
        _deploy(IComplianceModule(address(harness)), owner, PERIOD, new address[](1), new uint104[](2));
    }
}

/// @title RateLimitPolicy_ScreenDeposit_Test
/// @notice Tests the `screenDeposit` function of the `RateLimitPolicy` contract.
contract RateLimitPolicy_ScreenDeposit_Test is RateLimitPolicy_TestInit {
    /// @notice Tests that a deposit passes, even when the ETH limit is used up.
    function test_screenDeposit_limitUsedUp_succeeds() external {
        _screen(_ethItem(ETH_MAX));
        BridgeHookTypes.Item memory item = _ethItem(1 ether);
        item.direction = BridgeHookTypes.Direction.Deposit;

        vm.prank(address(harness));
        assertTrue(policy.screenDeposit(item, _parties()));
    }

    /// @notice Tests that only the module can screen a deposit.
    function testFuzz_screenDeposit_notModule_reverts(address _caller) external {
        vm.assume(_caller != address(harness));
        BridgeHookTypes.Item memory item = _ethItem(1 ether);
        item.direction = BridgeHookTypes.Direction.Deposit;

        vm.expectRevert(IRateLimitPolicy.RateLimitPolicy_Unauthorized.selector);
        vm.prank(_caller);
        policy.screenDeposit(item, _parties());
    }
}

/// @title RateLimitPolicy_ScreenWithdrawal_Test
/// @notice Tests the `screenWithdrawal` function of the `RateLimitPolicy` contract.
contract RateLimitPolicy_ScreenWithdrawal_Test is RateLimitPolicy_TestInit {
    /// @notice Tests that an ETH withdrawal within the limit passes and uses its amount.
    function test_screenWithdrawal_withinLimit_succeeds() external {
        BridgeHookTypes.Item memory item = _ethItem(4 ether);

        vm.prank(address(harness));
        assertTrue(policy.screenWithdrawal(item, _parties(), 0, 0));

        IRateLimitPolicy.Limit memory limit = policy.limits(ETH);
        assertEq(limit.max, ETH_MAX);
        assertEq(limit.used, 4 ether);
        assertEq(limit.updatedAt, block.timestamp);
        assertEq(policy.available(ETH), 6 ether);
    }

    /// @notice Tests that a withdrawal larger than what is available reverts.
    function test_screenWithdrawal_overLimit_reverts() external {
        _screen(_ethItem(8 ether));
        BridgeHookTypes.Item memory item = _ethItem(4 ether);

        vm.expectRevert(
            abi.encodeWithSelector(IRateLimitPolicy.RateLimitPolicy_LimitExceeded.selector, ETH, 4 ether, 2 ether)
        );
        vm.prank(address(harness));
        policy.screenWithdrawal(item, _parties(), 0, 0);
    }

    /// @notice Tests that a withdrawal that did not fit passes once enough has come back. A fifth
    ///         of the period brings back a fifth of the maximum.
    function test_screenWithdrawal_afterRefill_succeeds() external {
        _screen(_ethItem(8 ether));
        vm.warp(block.timestamp + PERIOD / 5);

        _screen(_ethItem(4 ether));

        assertEq(policy.available(ETH), 0);
    }

    /// @notice Tests that a withdrawal above the maximum never fits, however long it waits.
    function test_screenWithdrawal_aboveMax_reverts() external {
        vm.warp(block.timestamp + 10 * PERIOD);
        BridgeHookTypes.Item memory item = _ethItem(uint256(ETH_MAX) + 1);

        vm.expectRevert(
            abi.encodeWithSelector(
                IRateLimitPolicy.RateLimitPolicy_LimitExceeded.selector, ETH, uint256(ETH_MAX) + 1, ETH_MAX
            )
        );
        vm.prank(address(harness));
        policy.screenWithdrawal(item, _parties(), 0, 0);
    }

    /// @notice Tests that a withdrawal of nothing passes when the limit is used up.
    function test_screenWithdrawal_zeroAmount_succeeds() external {
        _screen(_ethItem(ETH_MAX));
        _screen(_ethItem(0));
        assertEq(policy.available(ETH), 0);
    }

    /// @notice Tests that a token withdrawal that the bridge holds escrow for uses the token's
    ///         limit, and only the token's.
    function test_screenWithdrawal_escrowedToken_succeeds() external {
        harness.setDeposits(l1Token, l2Token, 600 ether);

        _screen(_tokenItem(l1Token, l2Token, 600 ether));

        assertEq(policy.available(l1Token), 400 ether);
        assertEq(policy.available(ETH), ETH_MAX);
    }

    /// @notice Tests that a token withdrawal larger than what is available reverts.
    function test_screenWithdrawal_tokenOverLimit_reverts() external {
        harness.setDeposits(l1Token, l2Token, 2_000 ether);
        _screen(_tokenItem(l1Token, l2Token, 900 ether));
        BridgeHookTypes.Item memory item = _tokenItem(l1Token, l2Token, 200 ether);

        vm.expectRevert(
            abi.encodeWithSelector(
                IRateLimitPolicy.RateLimitPolicy_LimitExceeded.selector, l1Token, 200 ether, 100 ether
            )
        );
        vm.prank(address(harness));
        policy.screenWithdrawal(item, _parties(), 0, 0);
    }

    /// @notice Tests that a token withdrawal that the bridge does not hold enough escrow for uses
    ///         nothing, so a withdrawal through an L2 token of the sender's own cannot use up the
    ///         limit.
    function testFuzz_screenWithdrawal_unbackedToken_succeeds(uint256 _escrow, uint256 _amount) external {
        _amount = bound(_amount, 1, type(uint256).max);
        _escrow = bound(_escrow, 0, _amount - 1);
        harness.setDeposits(l1Token, l2Token, _escrow);

        _screen(_tokenItem(l1Token, l2Token, _amount));

        assertEq(policy.available(l1Token), TOKEN_MAX);
    }

    /// @notice Tests that a token withdrawal naming the zero address as its L1 token does not use
    ///         the ETH limit, which is listed under the same key.
    function test_screenWithdrawal_zeroAddressToken_succeeds() external {
        _screen(_tokenItem(address(0), l2Token, 1 ether));
        assertEq(policy.available(ETH), ETH_MAX);
    }

    /// @notice Tests that a withdrawal of an unlisted asset passes and writes nothing.
    function testFuzz_screenWithdrawal_unlisted_succeeds(uint256 _amount) external {
        address unlisted = makeAddr("unlisted");
        harness.setDeposits(unlisted, l2Token, _amount);

        _screen(_tokenItem(unlisted, l2Token, _amount));

        assertEq(policy.available(unlisted), type(uint256).max);
        assertEq(policy.limits(unlisted).updatedAt, 0);
    }

    /// @notice Tests what is available after a withdrawal and a wait against a model of the
    ///         xERC20 limit: the used amount comes back at max / period per second.
    function testFuzz_screenWithdrawal_refill_succeeds(uint104 _max, uint256 _use, uint256 _wait) external {
        _max = uint104(bound(_max, 1, type(uint104).max));
        _use = bound(_use, 0, _max);
        _wait = bound(_wait, 0, 3 * PERIOD);
        vm.prank(owner);
        policy.setLimit(ETH, _max);

        _screen(_ethItem(_use));
        vm.warp(block.timestamp + _wait);

        uint256 back = _wait >= PERIOD ? _max : uint256(_max) * _wait / PERIOD;
        uint256 used = back >= _use ? 0 : _use - back;
        assertEq(policy.available(ETH), _max - used);
    }

    /// @notice Tests that only the module can screen a withdrawal, so nobody else can use up a
    ///         limit.
    function testFuzz_screenWithdrawal_notModule_reverts(address _caller) external {
        vm.assume(_caller != address(harness));
        BridgeHookTypes.Item memory item = _ethItem(1 ether);

        vm.expectRevert(IRateLimitPolicy.RateLimitPolicy_Unauthorized.selector);
        vm.prank(_caller);
        policy.screenWithdrawal(item, _parties(), 0, 0);
    }
}

/// @title RateLimitPolicy_ScreenRelease_Test
/// @notice Tests the `screenRelease` function of the `RateLimitPolicy` contract.
contract RateLimitPolicy_ScreenRelease_Test is RateLimitPolicy_TestInit {
    /// @notice Tests that the module's request to release an item reverts, since this policy
    ///         never holds one.
    function test_screenRelease_nothingHeld_reverts() external {
        BridgeHookTypes.Item memory item = _ethItem(1 ether);

        vm.expectRevert(IRateLimitPolicy.RateLimitPolicy_NoHeldItems.selector);
        vm.prank(address(harness));
        policy.screenRelease(item, _parties(), 1);
    }

    /// @notice Tests that only the module can call.
    function testFuzz_screenRelease_notModule_reverts(address _caller) external {
        vm.assume(_caller != address(harness));
        BridgeHookTypes.Item memory item = _ethItem(1 ether);

        vm.expectRevert(IRateLimitPolicy.RateLimitPolicy_Unauthorized.selector);
        vm.prank(_caller);
        policy.screenRelease(item, _parties(), 1);
    }
}

/// @title RateLimitPolicy_SetLimit_Test
/// @notice Tests the `setLimit` function of the `RateLimitPolicy` contract.
contract RateLimitPolicy_SetLimit_Test is RateLimitPolicy_TestInit {
    /// @notice Tests that the owner lists an asset, which then has its whole maximum available.
    function test_setLimit_succeeds() external {
        address asset = makeAddr("asset");

        vm.expectEmit(address(policy));
        emit LimitSet(asset, 5 ether);
        vm.prank(owner);
        policy.setLimit(asset, 5 ether);

        IRateLimitPolicy.Limit memory limit = policy.limits(asset);
        assertEq(limit.max, 5 ether);
        assertEq(limit.used, 0);
        assertEq(limit.updatedAt, block.timestamp);
        assertEq(policy.available(asset), 5 ether);
    }

    /// @notice Tests that a new maximum keeps what is in use, with the numbers xERC20's
    ///         `_changeMinterLimit` gives: lowering 10 to 4 with 6 in use leaves nothing
    ///         available, and raising it to 12 then leaves 8.
    function test_setLimit_keepsWhatIsInUse_succeeds() external {
        _screen(_ethItem(6 ether));

        vm.startPrank(owner);
        policy.setLimit(ETH, 4 ether);
        assertEq(policy.available(ETH), 0);
        policy.setLimit(ETH, 12 ether);
        assertEq(policy.available(ETH), 8 ether);
        vm.stopPrank();

        // What is in use comes back at the new maximum's rate.
        vm.warp(block.timestamp + PERIOD / 4);
        assertEq(policy.available(ETH), 11 ether);
    }

    /// @notice Tests that a zero maximum unlists the asset, which then has no limit.
    function test_setLimit_zero_succeeds() external {
        _screen(_ethItem(ETH_MAX));

        vm.expectEmit(address(policy));
        emit LimitSet(ETH, 0);
        vm.prank(owner);
        policy.setLimit(ETH, 0);

        assertEq(policy.available(ETH), type(uint256).max);
        assertEq(policy.limits(ETH).updatedAt, 0);
        _screen(_ethItem(100 ether));
    }

    /// @notice Tests that only the owner can set a limit.
    function testFuzz_setLimit_notOwner_reverts(address _caller) external {
        vm.assume(_caller != owner);

        vm.expectRevert(bytes.concat(IRateLimitPolicy.OwnableUnauthorizedAccount.selector, abi.encode(_caller)));
        vm.prank(_caller);
        policy.setLimit(ETH, 1);
    }
}

/// @title RateLimitPolicy_Available_Test
/// @notice Tests the `available` function of the `RateLimitPolicy` contract.
contract RateLimitPolicy_Available_Test is RateLimitPolicy_TestInit {
    /// @notice Tests that an unlisted asset has the maximum uint256 available.
    function test_available_unlisted_succeeds() external view {
        assertEq(policy.available(address(0xdead)), type(uint256).max);
    }

    /// @notice Tests that what a withdrawal uses comes back linearly over one period, and no more.
    function test_available_refillsLinearly_succeeds() external {
        _screen(_ethItem(ETH_MAX));
        assertEq(policy.available(ETH), 0);

        vm.warp(block.timestamp + PERIOD / 4);
        assertEq(policy.available(ETH), ETH_MAX / 4);

        vm.warp(block.timestamp + PERIOD / 2);
        assertEq(policy.available(ETH), uint256(ETH_MAX) * 3 / 4);

        vm.warp(block.timestamp + PERIOD / 4);
        assertEq(policy.available(ETH), ETH_MAX);

        vm.warp(block.timestamp + PERIOD);
        assertEq(policy.available(ETH), ETH_MAX);
    }
}

/// @title RateLimitPolicy_RenounceOwnership_Test
/// @notice Tests the `renounceOwnership` function of the `RateLimitPolicy` contract.
contract RateLimitPolicy_RenounceOwnership_Test is RateLimitPolicy_TestInit {
    /// @notice Tests that the owner cannot renounce ownership.
    function test_renounceOwnership_owner_reverts() external {
        vm.expectRevert(IRateLimitPolicy.RateLimitPolicy_OwnershipNotRenounceable.selector);
        vm.prank(owner);
        policy.renounceOwnership();
    }
}

/// @title RateLimitPolicy_TransferOwnership_Test
/// @notice Tests the `transferOwnership` function of the `RateLimitPolicy` contract.
contract RateLimitPolicy_TransferOwnership_Test is RateLimitPolicy_TestInit {
    /// @notice Tests that ownership moves in two steps.
    function test_transferOwnership_succeeds() external {
        address newOwner = makeAddr("newOwner");

        vm.expectEmit(address(policy));
        emit OwnershipTransferStarted(owner, newOwner);
        vm.prank(owner);
        policy.transferOwnership(newOwner);
        assertEq(policy.pendingOwner(), newOwner);
        assertEq(policy.owner(), owner);

        vm.expectEmit(address(policy));
        emit OwnershipTransferred(owner, newOwner);
        vm.prank(newOwner);
        policy.acceptOwnership();
        assertEq(policy.owner(), newOwner);
    }
}
