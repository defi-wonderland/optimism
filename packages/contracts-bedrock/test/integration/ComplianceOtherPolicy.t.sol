// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

// Testing
import { ComplianceIntegration_TestInit } from "test/setup/ComplianceIntegrationTestInit.sol";

// Scripts
import { ConfigureOtherPolicy } from "scripts/deploy/compliance/ConfigureOtherPolicy.s.sol";
import { DeployComplianceModule } from "scripts/deploy/compliance/DeployComplianceModule.s.sol";
import { DeployUtils } from "scripts/libraries/DeployUtils.sol";

// Libraries
import { Types } from "src/libraries/Types.sol";

// Interfaces
import { IOtherPolicy } from "interfaces/compliance/IOtherPolicy.sol";
import { IPolicy } from "interfaces/compliance/IPolicy.sol";

/// @title ComplianceOtherPolicy_Integration_Test
/// @notice Runs OtherPolicy on the full deployment. The module is set as the Portal's hook
///         through the OPCM upgrade, then its policy is replaced by an OtherPolicy that
///         allowlists one address.
contract ComplianceOtherPolicy_Integration_Test is ComplianceIntegration_TestInit {
    address internal allowlisted = makeAddr("allowlisted");
    address internal recipient = makeAddr("recipient");

    IOtherPolicy internal otherPolicy;

    function setUp() public override {
        super.setUp();

        otherPolicy = IOtherPolicy(
            DeployUtils.create1({
                _name: "OtherPolicy",
                _args: DeployUtils.encodeConstructor(
                    abi.encodeCall(IOtherPolicy.__constructor__, (module, policyOwner, _one(allowlisted)))
                )
            })
        );
        vm.prank(moduleOwner);
        module.setPolicy(IPolicy(address(otherPolicy)));
    }

    /// @notice A deposit from an allowlisted EOA is published.
    function test_deposit_allowlisted_succeeds() external {
        _depositETH(allowlisted, allowlisted, AMOUNT);
        assertEq(_publishedDepositCount(), 1);
    }

    /// @notice A deposit from an address that is not allowlisted reverts.
    function test_deposit_notAllowlisted_reverts() external {
        vm.expectRevert(IOtherPolicy.OtherPolicy_DepositorNotAllowed.selector);
        _depositETH(anyone, anyone, AMOUNT);
    }

    /// @notice A deposit from an address that the owner removed reverts.
    function test_deposit_removedFromAllowlist_reverts() external {
        vm.prank(policyOwner);
        otherPolicy.removeFromAllowlist(_one(allowlisted));

        vm.expectRevert(IOtherPolicy.OtherPolicy_DepositorNotAllowed.selector);
        _depositETH(allowlisted, allowlisted, AMOUNT);
    }

    /// @notice A bridge deposit reverts even for an allowlisted EOA, since the Portal's caller is
    ///         the messenger.
    function test_bridgeDeposit_allowlisted_reverts() external {
        vm.expectRevert(IOtherPolicy.OtherPolicy_DepositorNotAllowed.selector);
        _depositBridgeETH(allowlisted, allowlisted, AMOUNT);
    }

    /// @notice An allowlisted address finalizes a withdrawal through the policy, with the proof
    ///         that this contract submitted.
    function test_finalizeWithdrawal_throughPolicy_succeeds() external {
        Types.WithdrawalTransaction memory wd = _withdrawal(0, anyone, recipient, AMOUNT);
        bytes32 withdrawalHash = _prove(wd);
        _warpToFinalizable(withdrawalHash);

        vm.prank(allowlisted);
        otherPolicy.finalizeWithdrawalTransactionExternalProof(wd, address(this));

        assertTrue(optimismPortal2.finalizedWithdrawals(withdrawalHash));
        assertEq(recipient.balance, AMOUNT);
    }

    /// @notice A finalization sent straight to the Portal reverts, even from an allowlisted
    ///         address, and the withdrawal stays finalizable through the policy.
    function test_finalizeWithdrawal_straightToPortal_reverts() external {
        Types.WithdrawalTransaction memory wd = _withdrawal(0, anyone, recipient, AMOUNT);
        bytes32 withdrawalHash = _prove(wd);
        _warpToFinalizable(withdrawalHash);

        vm.expectRevert(IOtherPolicy.OtherPolicy_WithdrawerNotAllowed.selector);
        vm.prank(allowlisted);
        optimismPortal2.finalizeWithdrawalTransactionExternalProof(wd, address(this));
        assertFalse(optimismPortal2.finalizedWithdrawals(withdrawalHash));

        vm.prank(allowlisted);
        otherPolicy.finalizeWithdrawalTransactionExternalProof(wd, address(this));
        assertTrue(optimismPortal2.finalizedWithdrawals(withdrawalHash));
    }

    /// @notice A new module deployed with DeployComplianceModule and ConfigureOtherPolicy, then set
    ///         as the Portal's hook by the OPCM upgrade, lets only the allowlisted address deposit.
    function test_configureOtherPolicy_hookGatesDeposits_succeeds() external {
        DeployComplianceModule.Output memory deployed = new DeployComplianceModule().run();
        ConfigureOtherPolicy.Input memory input;
        input.module = deployed.module;
        input.moduleImpl = deployed.moduleImpl;
        input.portal = optimismPortal2;
        input.moduleAdmin = address(proxyAdmin);
        input.moduleOwner = proxyAdmin.owner();
        input.policyOwner = policyOwner;
        input.allowlist = _one(allowlisted);
        new ConfigureOtherPolicy().run(input);

        _upgradeChain(address(deployed.module));
        assertEq(address(optimismPortal2.bridgeHook()), address(deployed.module), "bridge hook");

        _depositETH(allowlisted, allowlisted, AMOUNT);
        assertEq(_publishedDepositCount(), 1);

        vm.expectRevert(IOtherPolicy.OtherPolicy_DepositorNotAllowed.selector);
        _depositETH(anyone, anyone, AMOUNT);
    }
}
