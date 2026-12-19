// SPDX-License-Identifier: MIT
pragma solidity 0.8.15;

// Scripts
import { Script } from "forge-std/Script.sol";
import { console2 as console } from "forge-std/console2.sol";

// Libraries
import { DeployUtils } from "scripts/libraries/DeployUtils.sol";

// Interfaces
import { IL1CrossDomainMessenger } from "interfaces/L1/IL1CrossDomainMessenger.sol";
import { IL1StandardBridge } from "interfaces/L1/IL1StandardBridge.sol";
import { IOptimismPortal2 } from "interfaces/L1/IOptimismPortal2.sol";
import { ISystemConfig } from "interfaces/L1/ISystemConfig.sol";
import { IComplianceModule } from "interfaces/compliance/IComplianceModule.sol";
import { IPolicy } from "interfaces/compliance/IPolicy.sol";
import { IRateLimitPolicy } from "interfaces/compliance/IRateLimitPolicy.sol";
import { IProxy } from "interfaces/universal/IProxy.sol";
import { IProxyAdmin } from "interfaces/universal/IProxyAdmin.sol";

/// @title ConfigureRateLimitPolicy
/// @notice Run by the temporary admin from DeployComplianceModule once the chain's Portal exists,
///         in place of ConfigureComplianceModule. Deploys a RateLimitPolicy with its owner, period
///         and initial limits, initializes the module with its final owner, the policy and the
///         chain's addresses, then hands the proxy to its final admin. RateLimitPolicy never asks
///         the module to hold an item, so unlike ConfigureComplianceModule this script does not
///         keep the module's admin apart from the chain's upgrade authority. While the Portal uses
///         an unconfigured module as its hook, its deposits and withdrawal finalizations revert, so
///         on an existing chain run it before the upgrade that sets the hook.
contract ConfigureRateLimitPolicy is Script {
    /// @notice Input for the configuration.
    /// @custom:field module      The ComplianceModule proxy, to use as the chain's bridge hook.
    /// @custom:field moduleImpl  The ComplianceModule implementation.
    /// @custom:field portal      The chain's OptimismPortal. The bridge and messenger are read from
    ///                           its SystemConfig.
    /// @custom:field moduleAdmin Final admin of the module proxy, so the module's upgrade authority.
    /// @custom:field moduleOwner Final owner of the module, who sets its policy and can disable it.
    /// @custom:field policyOwner Owner of the policy, who sets limits.
    /// @custom:field period      Time a withdrawal's amount takes to come back in full.
    /// @custom:field assets      Assets limited from the start: L1 tokens, or address(0) for ETH.
    ///                           Only list tokens the L1 bridge escrows.
    /// @custom:field maxes       Maximum of each asset in `assets`, in the same order.
    struct Input {
        IComplianceModule module;
        IComplianceModule moduleImpl;
        IOptimismPortal2 portal;
        address moduleAdmin;
        address moduleOwner;
        address policyOwner;
        uint256 period;
        address[] assets;
        uint104[] maxes;
    }

    /// @notice ERC-7201 slot of OpenZeppelin v5's Initializable storage, which ComplianceModule uses.
    bytes32 internal constant OZ_V5_INITIALIZABLE_SLOT =
        0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a00;

    /// @notice Configures the module and hands over ownership.
    /// @param _input The input parameters.
    /// @return policy_ The deployed policy.
    function run(Input memory _input) public returns (IRateLimitPolicy policy_) {
        assertValidInput(_input);

        ISystemConfig systemConfig = _input.portal.systemConfig();
        IL1StandardBridge bridge = IL1StandardBridge(payable(systemConfig.l1StandardBridge()));
        IL1CrossDomainMessenger messenger = IL1CrossDomainMessenger(systemConfig.l1CrossDomainMessenger());
        IProxy proxy = IProxy(payable(address(_input.module)));

        // Deployed first because initialize requires the policy.
        vm.broadcast(msg.sender);
        policy_ = IRateLimitPolicy(
            DeployUtils.create1({
                _name: "RateLimitPolicy",
                _args: DeployUtils.encodeConstructor(
                    abi.encodeCall(
                        IRateLimitPolicy.__constructor__,
                        (_input.module, _input.policyOwner, _input.period, _input.assets, _input.maxes)
                    )
                )
            })
        );
        vm.label(address(policy_), "RateLimitPolicy");

        vm.broadcast(msg.sender);
        proxy.upgradeToAndCall(
            address(_input.moduleImpl),
            abi.encodeCall(
                IComplianceModule.initialize,
                (_input.moduleOwner, IPolicy(address(policy_)), _input.portal, messenger, bridge)
            )
        );

        vm.broadcast(msg.sender);
        proxy.changeAdmin(_input.moduleAdmin);

        assertValidOutput(_input, policy_, messenger, bridge);

        console.log("RateLimitPolicy:", address(policy_));
    }

    /// @notice Asserts that the broadcaster controls the unconfigured module and that no role stays
    ///         with the temporary key or can be used from L2. Only direct ownership through owner()
    ///         is checked, so a role behind a Safe that one of these accounts controls still passes.
    /// @param _input The input parameters.
    function assertValidInput(Input memory _input) public {
        require(address(_input.module) != address(0), "ConfigureRateLimitPolicy: module not set");
        require(address(_input.moduleImpl).code.length > 0, "ConfigureRateLimitPolicy: moduleImpl has no code");
        require(address(_input.portal) != address(0), "ConfigureRateLimitPolicy: portal not set");
        require(_input.moduleAdmin != address(0), "ConfigureRateLimitPolicy: moduleAdmin not set");
        require(_input.moduleOwner != address(0), "ConfigureRateLimitPolicy: moduleOwner not set");
        require(_input.policyOwner != address(0), "ConfigureRateLimitPolicy: policyOwner not set");
        require(_input.period != 0, "ConfigureRateLimitPolicy: period not set");
        require(
            _input.assets.length == _input.maxes.length, "ConfigureRateLimitPolicy: assets and maxes differ in length"
        );

        vm.prank(address(0));
        require(
            IProxy(payable(address(_input.module))).admin() == msg.sender,
            "ConfigureRateLimitPolicy: broadcaster is not the module admin"
        );

        // No role can be, or be owned by, the Portal, the L1CrossDomainMessenger or the broadcaster.
        // The Portal and the messenger call targets with calldata chosen on L2, so any L2 user could
        // act in that role.
        address messenger = _input.portal.systemConfig().l1CrossDomainMessenger();
        address[3] memory roles = [_input.moduleAdmin, _input.moduleOwner, _input.policyOwner];
        string[3] memory names = ["moduleAdmin", "moduleOwner", "policyOwner"];
        for (uint256 i; i < roles.length; i++) {
            address roleOwner = _ownerOf(roles[i]);
            require(
                roles[i] != address(_input.portal) && roles[i] != messenger && roleOwner != address(_input.portal)
                    && roleOwner != messenger,
                string.concat(
                    "ConfigureRateLimitPolicy: role is, or is owned by, the Portal or the L1 messenger: ", names[i]
                )
            );
            require(
                roles[i] != msg.sender && roleOwner != msg.sender,
                string.concat("ConfigureRateLimitPolicy: role is, or is owned by, the broadcaster: ", names[i])
            );
        }
    }

    /// @notice Asserts that the module is initialized and wired to the chain and the policy, that
    ///         the policy has the input's owner, period and limits, and that ownership has been
    ///         handed over.
    /// @param _input     The input parameters.
    /// @param _policy    The deployed policy.
    /// @param _messenger The chain's L1CrossDomainMessenger.
    /// @param _bridge    The chain's L1StandardBridge.
    function assertValidOutput(
        Input memory _input,
        IRateLimitPolicy _policy,
        IL1CrossDomainMessenger _messenger,
        IL1StandardBridge _bridge
    )
        public
    {
        vm.prank(address(0));
        require(
            IProxy(payable(address(_input.module))).admin() == _input.moduleAdmin,
            "ConfigureRateLimitPolicy: module admin mismatch"
        );
        require(
            DeployUtils.assertERC1967ImplementationSet(address(_input.module)) == address(_input.moduleImpl),
            "ConfigureRateLimitPolicy: module implementation mismatch"
        );
        DeployUtils.assertInitialized({
            _contractAddress: address(_input.module),
            _isProxy: true,
            _slot: uint256(OZ_V5_INITIALIZABLE_SLOT),
            _offset: 0
        });

        IComplianceModule module = _input.module;
        require(address(module.portal()) == address(_input.portal), "ConfigureRateLimitPolicy: module portal mismatch");
        require(
            address(module.l1CrossDomainMessenger()) == address(_messenger),
            "ConfigureRateLimitPolicy: module messenger mismatch"
        );
        require(address(module.bridge()) == address(_bridge), "ConfigureRateLimitPolicy: module bridge mismatch");
        require(address(module.policy()) == address(_policy), "ConfigureRateLimitPolicy: module policy mismatch");
        require(module.owner() == _input.moduleOwner, "ConfigureRateLimitPolicy: module owner mismatch");

        require(_policy.module() == address(module), "ConfigureRateLimitPolicy: policy module mismatch");
        require(_policy.owner() == _input.policyOwner, "ConfigureRateLimitPolicy: policy owner mismatch");
        require(_policy.period() == _input.period, "ConfigureRateLimitPolicy: policy period mismatch");
        for (uint256 i; i < _input.assets.length; i++) {
            require(_policy.limits(_input.assets[i]).max == _input.maxes[i], "ConfigureRateLimitPolicy: limit mismatch");
        }
    }

    /// @notice Returns the owner of an account with an owner() getter or zero for any other account.
    ///         Reverts if owner() returns a first word that is not an address.
    /// @param _account The account.
    /// @return owner_ The account's owner, or zero.
    function _ownerOf(address _account) internal view returns (address owner_) {
        (bool success, bytes memory data) = _account.staticcall(abi.encodeCall(IProxyAdmin.owner, ()));
        if (success && data.length >= 32) owner_ = abi.decode(data, (address));
    }
}
