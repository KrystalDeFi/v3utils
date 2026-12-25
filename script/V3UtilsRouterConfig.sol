// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.0;

import {Vm} from "forge-std/Vm.sol";

/// @notice Reads `script/config/v3router.json`. A chain's value is the one in its `chains` entry, else the one in
/// `defaults`. Misspelled keys, missing values and addresses with a wrong checksum are refused.
library V3UtilsRouterConfig {
    enum Kind {
        Uni,
        AlgebraV1,
        Aerodrome,
        Ramses,
        Integral
    }

    struct Nfpm {
        address nfpm;
        Kind kind;
    }

    struct Chain {
        string name;
        address admin; // gets DEFAULT_ADMIN_ROLE + ADMIN_ROLE; must be a Safe with code on the chain
        address withdrawer; // gets WITHDRAWER_ROLE
        address[] operators; // each gets OPERATOR_ROLE
        address feeTaker;
        address swapRouter;
        address weth;
        uint8 nativeMode; // JSON "wrapped" = 0 (WETH9-style wrapper), "enshrined" = 1 (ERC20 view of native: Arc)
        Nfpm[] nfpms; // JSON: address -> uni, algebrav1, aerodrome, ramses or integral
        address aeroGaugeFactory; // zero: no farm; else the farm goes on every aerodrome NFPM
        address aeroRewardToken; // AERO on Base, the leaf voter's RECEIPT_TOKEN (xAERO) elsewhere
        bool aeroCompound; // only AERO can be swapped, so only Base compounds
        address ramsesVoter; // zero: the ramses adapter claims no RAM/xRAM gauge rewards before taking a position
        string verifier; // forge verify-contract --verifier
        string verifierUrl; // empty with etherscan: Etherscan v2 for the chain id
    }

    string internal constant PATH = "script/config/v3router.json";
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    function load() internal view returns (string memory) {
        return vm.readFile(PATH);
    }

    /// @notice The wallet that deploys on every chain. It is part of the router's address and ends with no role.
    function deployer(string memory json) internal pure returns (address) {
        return _toAddress(vm.parseJsonString(json, ".deployer"));
    }

    function chain(string memory json, uint256 chainId) internal view returns (Chain memory c) {
        string memory at = string.concat(".chains.", vm.toString(chainId));
        require(vm.keyExistsJson(json, at), string.concat("chain ", vm.toString(chainId), " is not in ", PATH));
        _requireKnownKeys(json, at);
        _requireKnownKeys(json, ".defaults");

        c.name = vm.parseJsonString(json, _find(json, at, "name"));
        c.admin = _address(json, at, "admin");
        c.withdrawer = _address(json, at, "withdrawer");
        string[] memory ops = vm.parseJsonStringArray(json, _find(json, at, "operators"));
        c.operators = new address[](ops.length);
        for (uint256 i = 0; i < ops.length; i++) {
            c.operators[i] = _toAddress(ops[i]);
        }
        c.feeTaker = _address(json, at, "feeTaker");
        c.swapRouter = _address(json, at, "swapRouter");
        c.weth = _address(json, at, "weth");
        c.nativeMode = _nativeMode(vm.parseJsonString(json, _find(json, at, "nativeMode")));
        c.nfpms = _nfpms(json, _find(json, at, "nfpms"));
        c.aeroGaugeFactory = _address(json, at, "aeroGaugeFactory");
        if (c.aeroGaugeFactory != address(0)) {
            c.aeroRewardToken = _address(json, at, "aeroRewardToken");
            c.aeroCompound = vm.parseJsonBool(json, _find(json, at, "aeroCompound"));
        }
        c.ramsesVoter = _address(json, at, "ramsesVoter");
        c.verifier = vm.parseJsonString(json, _find(json, at, "verifier"));
        c.verifierUrl = vm.parseJsonString(json, _find(json, at, "verifierUrl"));
    }

    function _nfpms(string memory json, string memory at) private pure returns (Nfpm[] memory nfpms) {
        string[] memory keys = vm.parseJsonKeys(json, at);
        nfpms = new Nfpm[](keys.length);
        for (uint256 i = 0; i < keys.length; i++) {
            nfpms[i] = Nfpm(_toAddress(keys[i]), _kind(vm.parseJsonString(json, string.concat(at, ".", keys[i]))));
        }
    }

    /// @dev Path of `key` for the chain at `at`: its own value, else the default.
    function _find(string memory json, string memory at, string memory key) private view returns (string memory path) {
        path = string.concat(at, ".", key);
        if (vm.keyExistsJson(json, path)) return path;
        string memory fallback_ = string.concat(".defaults.", key);
        require(vm.keyExistsJson(json, fallback_), string.concat("missing ", path));
        return fallback_;
    }

    function _address(string memory json, string memory at, string memory key) private view returns (address) {
        return _toAddress(vm.parseJsonString(json, _find(json, at, key)));
    }

    /// @dev The checksum catches a mistyped address.
    function _toAddress(string memory s) private pure returns (address a) {
        a = vm.parseAddress(s);
        require(_eq(vm.toString(a), s), string.concat("wrong address checksum: ", s));
    }

    /// @dev A misspelled override would otherwise fall back to the default without a word.
    function _requireKnownKeys(string memory json, string memory at) private pure {
        string[15] memory known = [
            "name",
            "admin",
            "withdrawer",
            "operators",
            "feeTaker",
            "swapRouter",
            "weth",
            "nativeMode",
            "nfpms",
            "aeroGaugeFactory",
            "aeroRewardToken",
            "aeroCompound",
            "ramsesVoter",
            "verifier",
            "verifierUrl"
        ];
        string[] memory keys = vm.parseJsonKeys(json, at);
        for (uint256 i = 0; i < keys.length; i++) {
            bool ok;
            for (uint256 j = 0; j < known.length; j++) {
                ok = ok || _eq(keys[i], known[j]);
            }
            require(ok, string.concat("unknown key ", at, ".", keys[i]));
        }
    }

    function _nativeMode(string memory s) private pure returns (uint8) {
        if (_eq(s, "wrapped")) return 0;
        if (_eq(s, "enshrined")) return 1;
        revert(string.concat("nativeMode must be wrapped or enshrined: ", s));
    }

    function _kind(string memory s) private pure returns (Kind) {
        if (_eq(s, "uni")) return Kind.Uni;
        if (_eq(s, "algebrav1")) return Kind.AlgebraV1;
        if (_eq(s, "aerodrome")) return Kind.Aerodrome;
        if (_eq(s, "ramses")) return Kind.Ramses;
        if (_eq(s, "integral")) return Kind.Integral;
        revert(string.concat("unknown NFPM kind: ", s));
    }

    function _eq(string memory a, string memory b) private pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }
}
