// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

// Testing
import { ComplianceIntegration_TestInit } from "test/setup/ComplianceIntegrationTestInit.sol";
import { OptimismPortal2_TestInit } from "test/setup/OptimismPortal2TestInit.sol";

// Scripts
import { ConfigureRateLimitPolicy } from "scripts/deploy/compliance/ConfigureRateLimitPolicy.s.sol";
import { DeployComplianceModule } from "scripts/deploy/compliance/DeployComplianceModule.s.sol";

// Contracts
import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

// Libraries
import { Features } from "src/libraries/Features.sol";
import { Hashing } from "src/libraries/Hashing.sol";
import { Predeploys } from "src/libraries/Predeploys.sol";
import { Types } from "src/libraries/Types.sol";

// Interfaces
import { IRateLimitPolicy } from "interfaces/compliance/IRateLimitPolicy.sol";
import { IStandardBridge } from "interfaces/universal/IStandardBridge.sol";

/// @title ComplianceRateLimitPolicy_Blocklist_Harness
/// @notice An L1 token whose transfers to a blocked address revert, like a stablecoin with a
///         blocklist.
contract ComplianceRateLimitPolicy_Blocklist_Harness is ERC20 {
    mapping(address => bool) public blocked;

    constructor() ERC20("Blocklist Token", "BLT") { }

    function setBlocked(address _account, bool _blocked) external {
        blocked[_account] = _blocked;
    }

    function _transfer(address _from, address _to, uint256 _amount) internal override {
        require(!blocked[_to], "Blocklist: recipient is blocked");
        super._transfer(_from, _to, _amount);
    }
}

/// @title ComplianceRateLimitPolicy_Integration_Test
/// @notice Runs RateLimitPolicy on the full deployment, set up as a chain would be:
///         DeployComplianceModule, then ConfigureRateLimitPolicy with ETH and L1Token limited to
///         three times AMOUNT per day each, then the OPCM upgrade that sets the module as the
///         Portal's hook.
contract ComplianceRateLimitPolicy_Integration_Test is ComplianceIntegration_TestInit {
    address internal constant ETH = address(0);
    uint256 internal constant PERIOD = 1 days;
    uint104 internal constant MAX = uint104(3 * AMOUNT);

    address internal recipient = makeAddr("recipient");

    IRateLimitPolicy internal rateLimitPolicy;

    /// @notice Replaces the VisionPolicyV1 setup of ComplianceIntegration_TestInit. As there, the
    ///         upgrade runs before the dispute game used for proofs is created.
    function setUp() public override {
        skipIfSysFeatureEnabled(Features.CUSTOM_GAS_TOKEN);
        skipIfForkTest("ComplianceRateLimitPolicy_Integration_Test: upgrades the chain from its local deploy config");

        DeployComplianceModule.Output memory deployed = new DeployComplianceModule().run();
        module = deployed.module;
        rateLimitPolicy = new ConfigureRateLimitPolicy().run(_rateLimitInput(deployed));
        _upgradeChain(address(module));
        OptimismPortal2_TestInit.setUp();

        vm.recordLogs();
    }

    /// @notice The ConfigureRateLimitPolicy input: the chain's ProxyAdmin and its owner take the
    ///         module, and ETH and L1Token are limited from the start.
    function _rateLimitInput(DeployComplianceModule.Output memory _deployed)
        internal
        view
        returns (ConfigureRateLimitPolicy.Input memory input_)
    {
        input_.module = _deployed.module;
        input_.moduleImpl = _deployed.moduleImpl;
        input_.portal = optimismPortal2;
        input_.moduleAdmin = address(proxyAdmin);
        input_.moduleOwner = proxyAdmin.owner();
        input_.policyOwner = policyOwner;
        input_.period = PERIOD;
        input_.limits = new IRateLimitPolicy.InitialLimit[](2);
        input_.limits[0] = IRateLimitPolicy.InitialLimit({ asset: ETH, max: MAX });
        input_.limits[1] = IRateLimitPolicy.InitialLimit({ asset: address(L1Token), max: MAX });
    }

    /// @notice The deploy, configure and upgrade sequence leaves the module as the Portal's hook,
    ///         with the RateLimitPolicy and its initial limits.
    function test_configureRateLimitPolicy_hookAndLimits_succeeds() external view {
        assertEq(address(optimismPortal2.bridgeHook()), address(module), "bridge hook");
        assertEq(address(module.policy()), address(rateLimitPolicy), "module policy");
        assertEq(rateLimitPolicy.available(ETH), MAX, "ETH limit");
        assertEq(rateLimitPolicy.available(address(L1Token)), MAX, "L1Token limit");
    }

    /// @notice Proves two withdrawals and finalizes the first, which uses two thirds of the limit.
    function _useTwoThirds(
        Types.WithdrawalTransaction memory _first,
        Types.WithdrawalTransaction memory _second
    )
        internal
        returns (bytes32 secondHash_)
    {
        _prove(_first);
        secondHash_ = _prove(_second);
        _warpToFinalizable(secondHash_);
        optimismPortal2.finalizeWithdrawalTransaction(_first);
    }

    /// @notice An ETH withdrawal within the limit pays and uses its amount.
    function test_finalizeWithdrawal_withinLimit_succeeds() external {
        Types.WithdrawalTransaction memory wd = _withdrawal(0, anyone, recipient, 2 * AMOUNT);
        _warpToFinalizable(_prove(wd));

        optimismPortal2.finalizeWithdrawalTransaction(wd);

        assertEq(recipient.balance, 2 * AMOUNT);
        assertEq(rateLimitPolicy.available(ETH), AMOUNT);
    }

    /// @notice An ETH withdrawal over the limit reverts and undoes the finalization, ETH unlock
    ///         included, so the withdrawal stays finalizable.
    function test_finalizeWithdrawal_overLimit_reverts() external {
        Types.WithdrawalTransaction memory second = _withdrawal(1, anyone, recipient, 2 * AMOUNT);
        bytes32 secondHash = _useTwoThirds(_withdrawal(0, anyone, recipient, 2 * AMOUNT), second);
        uint256 vaultBalance = _ethVault().balance;

        vm.expectRevert(
            abi.encodeWithSelector(IRateLimitPolicy.RateLimitPolicy_LimitExceeded.selector, ETH, 2 * AMOUNT, AMOUNT)
        );
        optimismPortal2.finalizeWithdrawalTransaction(second);

        assertFalse(optimismPortal2.finalizedWithdrawals(secondHash));
        assertEq(_ethVault().balance, vaultBalance);
        assertEq(recipient.balance, 2 * AMOUNT);
    }

    /// @notice An ETH withdrawal that went over the limit finalizes once enough has come back. A
    ///         third of the period brings back a third of the maximum.
    function test_finalizeWithdrawal_afterRefill_succeeds() external {
        Types.WithdrawalTransaction memory second = _withdrawal(1, anyone, recipient, 2 * AMOUNT);
        bytes32 secondHash = _useTwoThirds(_withdrawal(0, anyone, recipient, 2 * AMOUNT), second);
        vm.warp(block.timestamp + PERIOD / 3);

        optimismPortal2.finalizeWithdrawalTransaction(second);

        assertTrue(optimismPortal2.finalizedWithdrawals(secondHash));
        assertEq(recipient.balance, 4 * AMOUNT);
        assertEq(rateLimitPolicy.available(ETH), 0);
    }

    /// @notice ETH withdrawn through the standard bridges uses the ETH limit.
    function test_finalizeWithdrawal_bridgeETH_succeeds() external {
        Types.WithdrawalTransaction memory wd = _bridgeETHWithdrawal(0, anyone, recipient, 2 * AMOUNT);
        _warpToFinalizable(_prove(wd));

        optimismPortal2.finalizeWithdrawalTransaction(wd);

        assertEq(recipient.balance, 2 * AMOUNT);
        assertEq(rateLimitPolicy.available(ETH), AMOUNT);
    }

    /// @notice A token withdrawal over the limit reverts and stays finalizable, and its tokens stay
    ///         in the bridge's escrow.
    function test_finalizeWithdrawal_tokenOverLimit_reverts() external {
        _depositERC20(anyone, anyone, 4 * AMOUNT);
        Types.WithdrawalTransaction memory second = _erc20Withdrawal(1, anyone, recipient, 2 * AMOUNT);
        bytes32 secondHash = _useTwoThirds(_erc20Withdrawal(0, anyone, recipient, 2 * AMOUNT), second);

        vm.expectRevert(
            abi.encodeWithSelector(
                IRateLimitPolicy.RateLimitPolicy_LimitExceeded.selector, address(L1Token), 2 * AMOUNT, AMOUNT
            )
        );
        optimismPortal2.finalizeWithdrawalTransaction(second);

        assertFalse(optimismPortal2.finalizedWithdrawals(secondHash));
        assertEq(L1Token.balanceOf(recipient), 2 * AMOUNT);
        _assertTokenCustody(2 * AMOUNT, 0);
    }

    /// @notice A token withdrawal that went over the limit finalizes once enough has come back.
    function test_finalizeWithdrawal_tokenAfterRefill_succeeds() external {
        _depositERC20(anyone, anyone, 4 * AMOUNT);
        Types.WithdrawalTransaction memory second = _erc20Withdrawal(1, anyone, recipient, 2 * AMOUNT);
        bytes32 secondHash = _useTwoThirds(_erc20Withdrawal(0, anyone, recipient, 2 * AMOUNT), second);
        vm.warp(block.timestamp + PERIOD / 3);

        optimismPortal2.finalizeWithdrawalTransaction(second);

        assertTrue(optimismPortal2.finalizedWithdrawals(secondHash));
        assertEq(L1Token.balanceOf(recipient), 4 * AMOUNT);
        assertEq(rateLimitPolicy.available(address(L1Token)), 0);
        _assertTokenCustody(0, 0);
    }

    /// @notice A withdrawal that names L1Token through an L2 token the bridge holds no escrow for
    ///         finalizes as a failed message, as it would without the policy, and uses nothing.
    ///         Otherwise anyone could use up the limit with a token of their own.
    function test_finalizeWithdrawal_unbackedPair_succeeds() external {
        _depositERC20(anyone, anyone, 4 * AMOUNT);
        bytes memory message = abi.encodeCall(
            IStandardBridge.finalizeBridgeERC20,
            (address(L1Token), makeAddr("fakeL2Token"), anyone, recipient, uint256(MAX), hex"")
        );
        Types.WithdrawalTransaction memory wd =
            _messageWithdrawal(0, Predeploys.L2_STANDARD_BRIDGE, address(l1StandardBridge), 0, message);
        bytes32 withdrawalHash = _prove(wd);
        _warpToFinalizable(withdrawalHash);

        optimismPortal2.finalizeWithdrawalTransaction(wd);

        assertTrue(optimismPortal2.finalizedWithdrawals(withdrawalHash));
        assertTrue(
            l1CrossDomainMessenger.failedMessages(
                Hashing.hashCrossDomainMessageV1(
                    wd.nonce, Predeploys.L2_STANDARD_BRIDGE, address(l1StandardBridge), 0, MESSAGE_GAS_LIMIT, message
                )
            )
        );
        assertEq(L1Token.balanceOf(recipient), 0);
        assertEq(rateLimitPolicy.available(address(L1Token)), MAX);
        _assertTokenCustody(4 * AMOUNT, 0);
    }

    /// @notice The limit counts a withdrawal when it finalizes. A token withdrawal whose relay
    ///         fails is counted then, and its replay through the messenger pays without asking the
    ///         policy again.
    function test_finalizeWithdrawal_failedRelay_succeeds() external {
        ComplianceRateLimitPolicy_Blocklist_Harness token = new ComplianceRateLimitPolicy_Blocklist_Harness();
        address l2Token = makeAddr("l2Token");
        vm.prank(policyOwner);
        rateLimitPolicy.setLimit(address(token), MAX);
        _depositToken(address(token), l2Token, anyone, anyone, 2 * AMOUNT);

        bytes memory message = abi.encodeCall(
            IStandardBridge.finalizeBridgeERC20, (address(token), l2Token, anyone, recipient, 2 * AMOUNT, hex"")
        );
        Types.WithdrawalTransaction memory wd =
            _messageWithdrawal(0, Predeploys.L2_STANDARD_BRIDGE, address(l1StandardBridge), 0, message);
        _warpToFinalizable(_prove(wd));

        token.setBlocked(recipient, true);
        optimismPortal2.finalizeWithdrawalTransaction(wd);
        assertEq(token.balanceOf(recipient), 0);
        assertEq(rateLimitPolicy.available(address(token)), AMOUNT);

        token.setBlocked(recipient, false);
        vm.prank(anyone);
        l1CrossDomainMessenger.relayMessage(
            wd.nonce, Predeploys.L2_STANDARD_BRIDGE, address(l1StandardBridge), 0, MESSAGE_GAS_LIMIT, message
        );
        assertEq(token.balanceOf(recipient), 2 * AMOUNT);
        assertEq(rateLimitPolicy.available(address(token)), AMOUNT);
    }

    /// @notice An asset without a limit is not limited.
    function test_finalizeWithdrawal_unlisted_succeeds() external {
        vm.prank(policyOwner);
        rateLimitPolicy.setLimit(ETH, 0);
        Types.WithdrawalTransaction memory wd = _withdrawal(0, anyone, recipient, 10 * AMOUNT);
        _warpToFinalizable(_prove(wd));

        optimismPortal2.finalizeWithdrawalTransaction(wd);

        assertEq(recipient.balance, 10 * AMOUNT);
    }

    /// @notice A withdrawal above the maximum never fits, however long it waits.
    function test_finalizeWithdrawal_aboveMax_reverts() external {
        Types.WithdrawalTransaction memory wd = _withdrawal(0, anyone, recipient, uint256(MAX) + 1);
        _warpToFinalizable(_prove(wd));
        vm.warp(block.timestamp + 10 * PERIOD);

        vm.expectRevert(
            abi.encodeWithSelector(IRateLimitPolicy.RateLimitPolicy_LimitExceeded.selector, ETH, uint256(MAX) + 1, MAX)
        );
        optimismPortal2.finalizeWithdrawalTransaction(wd);
    }

    /// @notice A withdrawal above the old maximum finalizes once the owner raises the limit.
    function test_finalizeWithdrawal_limitRaised_succeeds() external {
        Types.WithdrawalTransaction memory wd = _withdrawal(0, anyone, recipient, uint256(MAX) + 1);
        _warpToFinalizable(_prove(wd));
        vm.prank(policyOwner);
        rateLimitPolicy.setLimit(ETH, MAX + 1);

        optimismPortal2.finalizeWithdrawalTransaction(wd);

        assertEq(recipient.balance, uint256(MAX) + 1);
    }

    /// @notice A deposit is published when the ETH limit is used up.
    function test_depositETH_limitUsedUp_succeeds() external {
        Types.WithdrawalTransaction memory wd = _withdrawal(0, anyone, recipient, MAX);
        _warpToFinalizable(_prove(wd));
        optimismPortal2.finalizeWithdrawalTransaction(wd);
        assertEq(rateLimitPolicy.available(ETH), 0);

        _depositETH(anyone, anyone, AMOUNT);

        assertEq(_publishedDepositCount(), 1);
    }
}
