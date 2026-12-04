// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Hooks} from "v4-core/src/libraries/Hooks.sol";

/// @title HookMiner
/// @notice Finds a CREATE2 salt that puts a hook at an address whose low 14 bits equal its permission flags,
///         as the Uniswap v4 PoolManager requires.
library HookMiner {
    uint256 internal constant MAX_LOOP = 1_000_000;

    /// @param deployer The CREATE2 deployer (for scripts: the deterministic deployment proxy).
    /// @param flags The hook's permission flags.
    /// @param initCode Creation code followed by the ABI-encoded constructor arguments.
    /// @return hookAddress The address the hook will be deployed at.
    /// @return salt The salt to deploy it with.
    function find(address deployer, uint160 flags, bytes memory initCode)
        internal
        view
        returns (address hookAddress, bytes32 salt)
    {
        flags &= Hooks.ALL_HOOK_MASK;
        bytes32 initCodeHash = keccak256(initCode);
        for (uint256 i; i < MAX_LOOP; i++) {
            salt = bytes32(i);
            hookAddress = computeAddress(deployer, salt, initCodeHash);
            if (uint160(hookAddress) & Hooks.ALL_HOOK_MASK == flags && hookAddress.code.length == 0) {
                return (hookAddress, salt);
            }
        }
        revert("HookMiner: no salt found");
    }

    function computeAddress(address deployer, bytes32 salt, bytes32 initCodeHash)
        internal
        pure
        returns (address)
    {
        return address(
            uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), deployer, salt, initCodeHash))))
        );
    }
}
