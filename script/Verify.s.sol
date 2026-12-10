// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.0;

import "@openzeppelin/contracts/utils/Strings.sol";
import "./Common.s.sol";
import {builtInObservationTarget} from "./V3UtilsRouter.s.sol";

contract VerifyV3UtilsScript is CommonScript {
    function run() external view {
        address deploymentAddress = getV3UtilsDeploymentAddress();
        console.log("deployment address: ", deploymentAddress);
        console.log("\nrun script below to verify contract: \n");
        console.log(
            string.concat(
                "forge verify-contract ",
                Strings.toHexString(deploymentAddress),
                " src/V3Utils.sol:V3Utils",
                libraryFlags("v3utilslinker"),
                " --rpc-url ",
                vm.envString("RPC_URL"),
                verifierFlags()
            )
        );
    }

    // To ignore from test coverage
    function test() external {}
}

contract VerifyStructHashScript is CommonScript {
    function run() external view {
        address deploymentAddress = getStructHashDeploymentAddress();
        console.log("deployment address: ", deploymentAddress);
        console.log("\nrun script below to verify contract: \n");
        console.log(
            string.concat(
                "forge verify-contract ",
                Strings.toHexString(deploymentAddress),
                " src/StructHash.sol:StructHash",
                verifierFlags()
            )
        );
    }

    function test() external {}
}

contract VerifyNfpmScript is CommonScript {
    function run() external view {
        address deploymentAddress = getNfpmDeploymentAddress();
        console.log("deployment address: ", deploymentAddress);
        console.log("\nrun script below to verify contract: \n");
        console.log(
            string.concat(
                "forge verify-contract ", Strings.toHexString(deploymentAddress), " src/Nfpm.sol:Nfpm", verifierFlags()
            )
        );
    }

    function test() external {}
}

contract VerifyCommonLibScript is CommonScript {
    function run() external view {
        address deploymentAddress = getCommonLibDeploymentAddress();
        console.log("deployment address: ", deploymentAddress);
        console.log("\nrun script below to verify contract: \n");
        console.log(
            string.concat(
                "forge verify-contract ",
                Strings.toHexString(deploymentAddress),
                " src/CommonLib.sol:CommonLib",
                verifierFlags()
            )
        );
    }

    function test() external {}
}

contract VerifyV3AutomationScript is CommonScript {
    function run() external view {
        address deploymentAddress = getV3AutomationDeploymentAddress();
        console.log("deployment address: ", deploymentAddress);
        console.log("\nrun script below to verify contract: \n");
        console.log(
            string.concat(
                "forge verify-contract ",
                Strings.toHexString(deploymentAddress),
                " src/V3Automation.sol:V3Automation",
                libraryFlags("linker"),
                verifierFlags()
            )
        );
    }

    function test() external {}
}

/// V3UtilsRouter, its modules, adapters, farm, OrderValidator and PriceGuard are plain CREATE. Only the router links a
/// library, `AutomationPrice` (DELEGATECALL-linked; the deploy broadcast creates it first), so the router's command
/// carries `--libraries src/router/price/AutomationPrice.sol:AutomationPrice:<addr>` (V3ROUTER_DEPLOYED must list
/// AutomationPrice) and AutomationPrice itself is verified as a plain contract. `make verify-v3router` passes
/// V3ROUTER_DEPLOYED (`Name:address,Name:address`, read from the deploy broadcast) and this prints one
/// `forge verify-contract` per entry. Constructor args: AeroGaugeFarm (AERO_GAUGE_FACTORY, AERO_REWARD_TOKEN,
/// AERO_COMPOUND_ENABLED, as deployed), OrderValidator and PriceGuard (the script's constants), and the uni, aerodrome
/// and ramses adapters (the deploy script's per-chain table, else OBSERVATION_TARGET as deployed), and the ramses
/// adapter's RAMSES_VOTER, and the integral adapter's INTEGRAL_CUSTOM_DEPLOYERS.
contract VerifyV3UtilsRouterScript is CommonScript {
    function run() external view {
        string[] memory entries = vm.split(vm.envString("V3ROUTER_DEPLOYED"), ",");
        address lib;
        for (uint256 i = 0; i < entries.length; i++) {
            string[] memory kv = vm.split(entries[i], ":");
            require(kv.length == 2, "V3ROUTER_DEPLOYED entry must be Name:address");
            if (keccak256(bytes(kv[0])) == keccak256("AutomationPrice")) lib = vm.parseAddress(kv[1]);
        }
        for (uint256 i = 0; i < entries.length; i++) {
            string[] memory kv = vm.split(entries[i], ":");
            console.log(_verifyCmd(vm.parseAddress(kv[1]), kv[0], lib));
        }
    }

    function _verifyCmd(address a, string memory name, address lib) internal view returns (string memory) {
        return string.concat(
            "forge verify-contract ",
            Strings.toHexString(a),
            " ",
            _path(name),
            ":",
            name,
            _constructorArgs(name),
            _libraryFlag(name, lib),
            " --rpc-url ",
            vm.envString("RPC_URL"),
            verifierFlags()
        );
    }

    function _path(string memory name) internal pure returns (string memory) {
        bytes32 h = keccak256(bytes(name));
        if (h == keccak256("V3UtilsRouter")) return "src/router/V3UtilsRouter.sol";
        if (h == keccak256("CoreMint") || h == keccak256("CoreModify")) {
            return string.concat("src/router/modules/", name, ".sol");
        }
        if (h == keccak256("AeroGaugeFarm")) return "src/router/farms/AeroGaugeFarm.sol";
        if (h == keccak256("OrderValidator")) return "src/router/validator/OrderValidator.sol";
        if (h == keccak256("PriceGuard") || h == keccak256("AutomationPrice")) {
            return string.concat("src/router/price/", name, ".sol");
        }
        if (
            h == keccak256("UniV3Adapter") || h == keccak256("AlgebraV1Adapter") || h == keccak256("AerodromeAdapter")
                || h == keccak256("RamsesV3Adapter") || h == keccak256("AlgebraIntegralAdapter")
        ) return string.concat("src/router/adapters/", name, ".sol");
        revert(string.concat("unknown contract: ", name));
    }

    function _libraryFlag(string memory name, address lib) internal pure returns (string memory) {
        if (keccak256(bytes(name)) != keccak256("V3UtilsRouter")) return "";
        require(lib != address(0), "V3ROUTER_DEPLOYED must list AutomationPrice (the router links it)");
        return
            string.concat(
                " --libraries src/router/price/AutomationPrice.sol:AutomationPrice:", Strings.toHexString(lib)
            );
    }

    function _constructorArgs(string memory name) internal view returns (string memory) {
        bytes32 h = keccak256(bytes(name));
        bytes memory args;
        if (h == keccak256("AeroGaugeFarm")) {
            args = abi.encode(
                vm.envAddress("AERO_GAUGE_FACTORY"),
                vm.envAddress("AERO_REWARD_TOKEN"),
                vm.envOr("AERO_COMPOUND_ENABLED", false)
            );
        } else if (h == keccak256("OrderValidator")) {
            args = abi.encode(uint64(18446744073709551));
        } else if (h == keccak256("PriceGuard")) {
            args = abi.encode(int24(200));
        } else if (h == keccak256("UniV3Adapter") || h == keccak256("AerodromeAdapter")) {
            args = abi.encode(_observationTarget());
        } else if (h == keccak256("AlgebraIntegralAdapter")) {
            args = abi.encode(vm.envOr("INTEGRAL_CUSTOM_DEPLOYERS", ",", new address[](0)));
        } else if (h == keccak256("RamsesV3Adapter")) {
            args = abi.encode(_observationTarget(), vm.envAddress("RAMSES_VOTER"));
        } else {
            return "";
        }
        return string.concat(" --constructor-args ", vm.toString(args));
    }

    function _observationTarget() internal view returns (uint16) {
        uint16 builtIn = builtInObservationTarget(block.chainid);
        return builtIn != 0 ? builtIn : uint16(vm.envUint("OBSERVATION_TARGET"));
    }

    function test() external {}
}
