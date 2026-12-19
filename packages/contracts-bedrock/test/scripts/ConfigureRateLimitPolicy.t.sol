// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

// Testing
import { CommonTest } from "test/setup/CommonTest.sol";

// Scripts
import { ConfigureRateLimitPolicy } from "scripts/deploy/compliance/ConfigureRateLimitPolicy.s.sol";
import { DeployComplianceModule } from "scripts/deploy/compliance/DeployComplianceModule.s.sol";

// Libraries
import { DeployUtils } from "scripts/libraries/DeployUtils.sol";

// Interfaces
import { IOptimismPortal2 } from "interfaces/L1/IOptimismPortal2.sol";
import { IComplianceModule } from "interfaces/compliance/IComplianceModule.sol";
import { IRateLimitPolicy } from "interfaces/compliance/IRateLimitPolicy.sol";
import { IProxy } from "interfaces/universal/IProxy.sol";
import { IProxyAdmin } from "interfaces/universal/IProxyAdmin.sol";

/// @title ConfigureRateLimitPolicy_TestInit
/// @notice Shared setup: a module proxy whose admin is this contract, which acts as the temporary
///         admin. The input hands the module to the chain's ProxyAdmin and its owner, and limits ETH
///         and one token.
contract ConfigureRateLimitPolicy_TestInit is CommonTest {
    ConfigureRateLimitPolicy internal script;

    IComplianceModule internal module;

    address internal policyOwner = makeAddr("policyOwner");
    address internal limitedToken = makeAddr("limitedToken");

    uint256 internal constant PERIOD = 1 days;
    uint104 internal constant ETH_MAX = 10 ether;
    uint104 internal constant TOKEN_MAX = 1_000 ether;

    function setUp() public virtual override {
        super.setUp();
        script = new ConfigureRateLimitPolicy();

        module = IComplianceModule(
            DeployUtils.create1({
                _name: "Proxy",
                _args: DeployUtils.encodeConstructor(abi.encodeCall(IProxy.__constructor__, (address(this))))
            })
        );
    }

    /// @notice Returns the module proxy's admin.
    function _adminOf(IComplianceModule _module) internal returns (address) {
        vm.prank(address(0));
        return IProxy(payable(address(_module))).admin();
    }

    /// @notice A valid input. Any contract passes the implementation's code check, and the input
    ///         tests revert before it is used.
    function _input() internal view returns (ConfigureRateLimitPolicy.Input memory input_) {
        input_.module = module;
        input_.moduleImpl = IComplianceModule(address(optimismPortal2));
        input_.portal = IOptimismPortal2(payable(address(optimismPortal2)));
        input_.moduleAdmin = address(proxyAdmin);
        input_.moduleOwner = proxyAdmin.owner();
        input_.policyOwner = policyOwner;
        input_.period = PERIOD;
        input_.assets = new address[](2);
        input_.assets[0] = address(0);
        input_.assets[1] = limitedToken;
        input_.maxes = new uint104[](2);
        input_.maxes[0] = ETH_MAX;
        input_.maxes[1] = TOKEN_MAX;
    }

    /// @notice Deploys the module with DeployComplianceModule and configures it.
    function _deployAndConfigure()
        internal
        returns (ConfigureRateLimitPolicy.Input memory input_, IRateLimitPolicy policy_)
    {
        DeployComplianceModule.Output memory deployed = new DeployComplianceModule().run();

        input_ = _input();
        input_.module = deployed.module;
        input_.moduleImpl = deployed.moduleImpl;
        policy_ = script.run(input_);
    }
}

/// @title ConfigureRateLimitPolicy_Run_Test
/// @notice Tests the configuration and handover of the ComplianceModule with a RateLimitPolicy.
contract ConfigureRateLimitPolicy_Run_Test is ConfigureRateLimitPolicy_TestInit {
    /// @notice Tests the full flow: deploy, then configure and hand over.
    function test_run_succeeds() public {
        (ConfigureRateLimitPolicy.Input memory input, IRateLimitPolicy policy) = _deployAndConfigure();
        IComplianceModule deployed = input.module;

        assertEq(_adminOf(deployed), address(proxyAdmin), "module admin");
        assertEq(deployed.owner(), proxyAdmin.owner(), "module owner");
        assertEq(address(deployed.portal()), address(optimismPortal2), "module portal");
        assertEq(address(deployed.l1CrossDomainMessenger()), address(l1CrossDomainMessenger), "module messenger");
        assertEq(address(deployed.bridge()), address(l1StandardBridge), "module bridge");
        assertEq(address(deployed.policy()), address(policy), "module policy");

        assertEq(policy.module(), address(deployed), "policy module");
        assertEq(policy.owner(), policyOwner, "policy owner");
        assertEq(policy.period(), PERIOD, "policy period");
        assertEq(policy.available(address(0)), ETH_MAX, "ETH limit");
        assertEq(policy.available(limitedToken), TOKEN_MAX, "token limit");
    }

    /// @notice Tests that the chain's ProxyAdmin owner can upgrade the module through the chain's
    ///         ProxyAdmin.
    function test_run_chainProxyAdminUpgrades_succeeds() public {
        (ConfigureRateLimitPolicy.Input memory input,) = _deployAndConfigure();
        address newImpl = DeployUtils.create1({
            _name: "ComplianceModule",
            _args: DeployUtils.encodeConstructor(abi.encodeCall(IComplianceModule.__constructor__, ()))
        });

        vm.prank(proxyAdmin.owner());
        proxyAdmin.upgrade(payable(address(input.module)), newImpl);

        vm.prank(address(0));
        assertEq(IProxy(payable(address(input.module))).implementation(), newImpl, "module implementation");
        // Storage is kept across the upgrade.
        assertEq(address(input.module.portal()), address(optimismPortal2), "module portal");
    }

    /// @notice Tests that only the module proxy's admin can configure the module.
    function test_run_broadcasterNotModuleAdmin_reverts() public {
        ConfigureRateLimitPolicy.Input memory input = _input();
        IProxy(payable(address(module))).changeAdmin(address(proxyAdmin));
        vm.expectRevert("ConfigureRateLimitPolicy: broadcaster is not the module admin");
        script.run(input);
    }

    /// @notice Tests that every role must be set.
    function test_run_zeroRole_reverts() public {
        ConfigureRateLimitPolicy.Input memory input = _input();
        input.moduleAdmin = address(0);
        vm.expectRevert("ConfigureRateLimitPolicy: moduleAdmin not set");
        script.run(input);

        input = _input();
        input.moduleOwner = address(0);
        vm.expectRevert("ConfigureRateLimitPolicy: moduleOwner not set");
        script.run(input);

        input = _input();
        input.policyOwner = address(0);
        vm.expectRevert("ConfigureRateLimitPolicy: policyOwner not set");
        script.run(input);
    }

    /// @notice Tests that the period must be set.
    function test_run_zeroPeriod_reverts() public {
        ConfigureRateLimitPolicy.Input memory input = _input();
        input.period = 0;
        vm.expectRevert("ConfigureRateLimitPolicy: period not set");
        script.run(input);
    }

    /// @notice Tests that every asset needs a maximum.
    function test_run_lengthMismatch_reverts() public {
        ConfigureRateLimitPolicy.Input memory input = _input();
        input.maxes = new uint104[](1);
        vm.expectRevert("ConfigureRateLimitPolicy: assets and maxes differ in length");
        script.run(input);
    }

    /// @notice Tests that no role can be the L1CrossDomainMessenger or the Portal, which call
    ///         targets with calldata chosen on L2.
    function test_run_roleIsL2Reachable_reverts() public {
        ConfigureRateLimitPolicy.Input memory input = _input();
        input.policyOwner = address(l1CrossDomainMessenger);
        vm.expectRevert(
            "ConfigureRateLimitPolicy: role is, or is owned by, the Portal or the L1 messenger: policyOwner"
        );
        script.run(input);

        input = _input();
        input.moduleOwner = address(optimismPortal2);
        vm.expectRevert(
            "ConfigureRateLimitPolicy: role is, or is owned by, the Portal or the L1 messenger: moduleOwner"
        );
        script.run(input);
    }

    /// @notice Tests that no role can be owned by the L1CrossDomainMessenger.
    function test_run_roleOwnedByMessenger_reverts() public {
        address messengerProxyAdmin = DeployUtils.create1({
            _name: "ProxyAdmin",
            _args: DeployUtils.encodeConstructor(
                abi.encodeCall(IProxyAdmin.__constructor__, (address(l1CrossDomainMessenger)))
            )
        });

        ConfigureRateLimitPolicy.Input memory input = _input();
        input.moduleAdmin = messengerProxyAdmin;
        vm.expectRevert(
            "ConfigureRateLimitPolicy: role is, or is owned by, the Portal or the L1 messenger: moduleAdmin"
        );
        script.run(input);
    }

    /// @notice Tests that no role can stay with the temporary key.
    function test_run_roleIsBroadcaster_reverts() public {
        ConfigureRateLimitPolicy.Input memory input = _input();
        input.policyOwner = address(this);
        vm.expectRevert("ConfigureRateLimitPolicy: role is, or is owned by, the broadcaster: policyOwner");
        script.run(input);
    }

    /// @notice Tests that an implementation without code is rejected.
    function test_run_implementationWithoutCode_reverts() public {
        ConfigureRateLimitPolicy.Input memory input = _input();
        input.moduleImpl = IComplianceModule(makeAddr("noCode"));
        vm.expectRevert("ConfigureRateLimitPolicy: moduleImpl has no code");
        script.run(input);
    }
}
