// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {PoolKey, Position} from "../../../src/router/RouterTypes.sol";
import {RouterStorage} from "../../../src/router/RouterStorage.sol";
import {FlowReport} from "../../../src/router/base/FlowReport.sol";

/// @dev Module stand-in, delegatecalled by the router.
contract MockModule {
    error Boom(uint256 code);

    /// @dev Returns the sender the module sees and the address it runs as.
    function ping() external payable returns (address sender, address self) {
        return (msg.sender, address(this));
    }

    /// @dev Writes router storage, to show the module runs in the router's context.
    function poke(address feeTaker) external {
        RouterStorage.layout().feeTaker = feeTaker;
    }

    /// @dev Reverts with a custom error, to show reverts bubble unchanged.
    function boom() external pure {
        revert Boom(42);
    }

    /// @dev Sets the NFT receive record and returns without clearing it (the router must clear it).
    function expectNft(bytes32 record) external {
        RouterStorage.layout().expectedNft = record;
    }

    /// @dev Sets `record`, then has `nfpm` deliver `tokenId` from `from` into the router by its receiver hook, as a
    /// farm does around a gauge withdraw. Clears the record after.
    function receiveNft(MockNfpm nfpm, address from, uint256 tokenId, bytes32 record) external returns (bytes4 ret) {
        RouterStorage.layout().expectedNft = record;
        ret = nfpm.deliver(address(this), from, tokenId);
        RouterStorage.layout().expectedNft = bytes32(0);
    }

    /// @dev Has `payer` send `amount` of native into the router mid-flow (as an aggregator or NFPM paying native does).
    function receiveNative(MockNativePayer payer, uint256 amount) external {
        payer.pay(address(this), amount);
    }

    /// @dev Test-only ERC-7201 slot for the `position` / `poolState` stubs (the mock runs delegatecalled as an adapter).
    /// keccak256(abi.encode(uint256(keccak256("v3utils.test.MockModule.view")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant VIEW_SLOT =
        keccak256(abi.encode(uint256(keccak256("v3utils.test.MockModule.view")) - 1)) & ~bytes32(uint256(0xff));

    struct ViewStore {
        Position position;
        uint160 sqrtPriceX96;
        int24 tick;
        int24 tickSpacing;
        uint256 tokenId;
        bytes32 keyHash;
        uint256 mintNext;
        bool cold;
        address earnToken0;
        uint256 earnAmount0;
        address earnToken1;
        uint256 earnAmount1;
        address feeToken;
        uint256 feeAmount;
        address mintFromNfpm;
        uint256 mintFromId;
    }

    function _view() private pure returns (ViewStore storage v) {
        bytes32 slot = VIEW_SLOT;
        assembly {
            v.slot := slot
        }
    }

    error WrongView();

    /// @dev Also records the tokenId and pool the stubs must be asked about; any other query reverts `WrongView()`.
    function setView(Position memory p, uint160 sqrtPriceX96, int24 tick, int24 tickSpacing, uint256 tokenId) external {
        ViewStore storage v = _view();
        v.position = p;
        v.sqrtPriceX96 = sqrtPriceX96;
        v.tick = tick;
        v.tickSpacing = tickSpacing;
        v.tokenId = tokenId;
        v.keyHash = keccak256(abi.encode(p.key));
    }

    /// @dev The id the flow fallback reports as minted (0: none), as `adjustRange` does.
    function setMint(uint256 newTokenId) external {
        _view().mintNext = newTokenId;
    }

    /// @dev The position the flow fallback reports a user mint (under `execute`) replaced, as `adjustRange` does.
    function setMintFrom(address nfpm, uint256 tokenId) external {
        ViewStore storage v = _view();
        v.mintFromNfpm = nfpm;
        v.mintFromId = tokenId;
    }

    /// @dev Whether `ensureObservations` reports the TWAP served (default: yes).
    function setReady(bool ready) external {
        _view().cold = !ready;
    }

    /// @dev Two earnings the flow fallback reports, as a real flow does through `FlowReport`.
    function setEarn(address token0, uint256 amount0, address token1, uint256 amount1) external {
        ViewStore storage v = _view();
        v.earnToken0 = token0;
        v.earnAmount0 = amount0;
        v.earnToken1 = token1;
        v.earnAmount1 = amount1;
    }

    /// @dev One fee the flow fallback reports as sent to the fee taker, as a real flow does through `FlowReport.fee`.
    function setFee(address token, uint256 amount) external {
        ViewStore storage v = _view();
        v.feeToken = token;
        v.feeAmount = amount;
    }

    /// @dev Reports one earning directly (to show a user `execute` records nothing).
    function earn(address token, uint256 amount) external {
        FlowReport.earned(token, amount);
    }

    function earnedLengths() external view returns (uint256, uint256) {
        RouterStorage.Layout storage s = RouterStorage.layout();
        return (s.earnedTokens.length + s.feeTokens.length, s.earnedAmounts.length + s.feeAmounts.length);
    }

    function ensureObservations(address, PoolKey calldata) external payable returns (address, bool) {
        return (address(0xBEEF), !_view().cold);
    }

    function position(address, uint256 tokenId) external view returns (Position memory) {
        ViewStore storage v = _view();
        // the position set, or the one the flow reports as minted (the router reads its pool to record the reference)
        if (tokenId != v.tokenId && (v.mintNext == 0 || tokenId != v.mintNext)) revert WrongView();
        return v.position;
    }

    function poolState(address, PoolKey calldata key) external view returns (uint160, int24, int24) {
        ViewStore storage v = _view();
        if (keccak256(abi.encode(key)) != v.keyHash) revert WrongView();
        return (v.sqrtPriceX96, v.tick, v.tickSpacing);
    }

    /// @dev Catches the automation flow selectors: returns the recorded automation state and the calldata it got.
    /// Leaves a stale NFT record behind, which the router must clear.
    fallback(bytes calldata data) external returns (bytes memory) {
        RouterStorage.Layout storage s = RouterStorage.layout();
        s.expectedNft = keccak256(data);
        s.mintedTokenId = _view().mintNext; // unconditional, so the router's own clearing is what tests observe
        ViewStore storage v = _view();
        if (s.automationAccount == address(0) && v.mintNext != 0) {
            // as adjustRange: a user mint also names the position it replaced
            s.mintedFromNfpm = v.mintFromNfpm;
            s.mintedFromTokenId = v.mintFromId;
        }
        FlowReport.earned(v.earnToken0, v.earnAmount0);
        FlowReport.earned(v.earnToken1, v.earnAmount1);
        FlowReport.fee(v.feeToken, v.feeAmount);
        return abi.encode(s.automationAccount, s.automationTarget, data);
    }
}

/// @dev Pays native to `to` from a balance the test dealt it; reverts bubble unchanged.
contract MockNativePayer {
    function pay(address to, uint256 amount) external {
        (bool ok, bytes memory ret) = to.call{value: amount}("");
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }
}

/// @dev Farm stand-in (delegatecalled): reports `staker` as the holder of every token.
contract MockFarm {
    address public immutable staker;

    constructor(address staker_) {
        staker = staker_;
    }

    function isStakedBy(address, uint256, address account) external view returns (bool) {
        return account == staker;
    }

    /// @dev The reward token the router passes the validator for a staked position.
    function rewardToken() external pure returns (address) {
        return address(0xAEF0);
    }
}

/// @dev Farm stand-in (delegatecalled) whose holder check always reverts.
contract MockRevertingFarm {
    error FarmDown();

    function isStakedBy(address, uint256, address) external pure returns (bool) {
        revert FarmDown();
    }
}

/// @dev Smart account whose ERC-1271 check accepts any signature by its owner, without binding it to this account.
contract MockOwnerSignedAccount {
    address private immutable _owner;

    constructor(address owner_) {
        _owner = owner_;
    }

    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4) {
        return ECDSA.recover(hash, signature) == _owner ? this.isValidSignature.selector : bytes4(0);
    }
}

/// @dev NFPM stand-in: an ownerOf table (reverting for unknown tokens, as ERC721 does) and a hook-calling delivery.
contract MockNfpm {
    mapping(uint256 => address) private _owners;

    function setOwner(uint256 tokenId, address owner) external {
        _owners[tokenId] = owner;
    }

    function ownerOf(uint256 tokenId) external view returns (address owner) {
        owner = _owners[tokenId];
        if (owner == address(0)) revert("ERC721: invalid token ID");
    }

    /// @dev Calls `to`'s receiver hook as `safeTransferFrom` would, with the caller as operator.
    function deliver(address to, address from, uint256 tokenId) external returns (bytes4) {
        return IERC721Receiver(to).onERC721Received(msg.sender, from, tokenId, "");
    }
}

/// @dev Module that calls back into the router (it runs as the router, so `address(this)` is the router).
/// `reenter(call)` makes `call` from `execute`; the fallback (registered under an automation flow selector) makes the
/// call abi-encoded in its params, from `executeAutomation`.
contract MockReentrantModule {
    function reenter(bytes calldata call) external {
        _call(call);
    }

    fallback(bytes calldata data) external returns (bytes memory) {
        _call(abi.decode(data[4:], (bytes)));
        return "";
    }

    function _call(bytes memory call) private {
        (bool ok, bytes memory ret) = address(this).call(call);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }
}

contract MockERC20 is ERC20 {
    constructor() ERC20("Mock", "MCK") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract MockERC721 is ERC721 {
    constructor() ERC721("MockNft", "MNFT") {}

    function mint(address to, uint256 tokenId) external {
        _mint(to, tokenId);
    }
}

/// @dev ERC20 stand-in with configurable decimals (for the ENSHRINED native scale).
contract MockDecimalsToken {
    uint8 public immutable decimals;

    constructor(uint8 decimals_) {
        decimals = decimals_;
    }
}

/// @dev Flow stand-in that always reverts, for "a reverted run leaves no mark" tests.
contract MockRevertingFlow {
    error FlowFailed();

    fallback() external payable {
        revert FlowFailed();
    }
}
