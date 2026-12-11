// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {V3UtilsRouter} from "../../../src/router/V3UtilsRouter.sol";
import {AlgebraIntegralAdapter, IncentiveKey} from "../../../src/router/adapters/AlgebraIntegralAdapter.sol";
import {CoreHarness} from "../mocks/CoreHarness.sol";
import {MockSwapRouter} from "../mocks/MockSwapRouter.sol";
import {MockWETH} from "../mocks/MockERC20.sol";

/// @dev Integral NFPM stand-in with a farming center.
contract MockIntegralFarmNfpm is ERC721 {
    address public farmingCenter;
    mapping(uint256 => address) public tokenFarmedIn;

    constructor() ERC721("N", "N") {}

    function mint(address to, uint256 id) external {
        _mint(to, id);
    }

    function setCenter(address c) external {
        farmingCenter = c;
    }

    function setFarmedIn(uint256 id, address c) external {
        tokenFarmedIn[id] = c;
    }

    function isApprovedOrOwner(address s, uint256 id) external view returns (bool) {
        return _isApprovedOrOwner(s, id);
    }
}

/// @dev FarmingCenter and AlgebraEternalFarming v1.2.3 in one, with their getters: rewards accrue at 1e18 a second;
/// `collectRewards` credits them as `_accountRewards` does, to `rewards[address(0)]` (forfeited) within the buffer
/// of `enteredTimestamp` unless the owner is exempt.
contract MockFarmingV123 {
    struct Farm {
        uint128 liquidity;
        int24 tickLower;
        int24 tickUpper;
        uint64 enteredTimestamp;
        uint256 innerRewardGrowth0;
        uint256 innerRewardGrowth1;
    }

    bytes32 internal constant INCENTIVE = keccak256("incentive");
    address internal constant POOL = address(0x1234);

    MockIntegralFarmNfpm public nfpm;
    uint64 public defaultFarmingBuffer;
    mapping(address => uint64) public poolFarmingBuffer;
    mapping(address => bool) public isBufferExempt;
    mapping(uint256 => bytes32) public deposits;
    mapping(uint256 => mapping(bytes32 => Farm)) public farms;
    mapping(uint256 => uint256) public lastUpdate;
    mapping(address => uint256) public rewards;
    bool public refuse;

    constructor(MockIntegralFarmNfpm n, uint64 buffer) {
        nfpm = n;
        defaultFarmingBuffer = buffer;
    }

    function eternalFarming() external view returns (address) {
        return address(this);
    }

    function enter(uint256 id) external {
        deposits[id] = INCENTIVE;
        farms[id][INCENTIVE].enteredTimestamp = uint64(block.timestamp);
        lastUpdate[id] = block.timestamp;
    }

    function setPoolBuffer(uint64 b) external {
        poolFarmingBuffer[POOL] = b;
    }

    function setRefuse(bool r) external {
        refuse = r;
    }

    function setExempt(address owner, bool e) external {
        isBufferExempt[owner] = e;
    }

    function incentiveKeys(bytes32) external pure returns (address, address, address, uint256) {
        return (address(0xBEEF), address(0), POOL, 0);
    }

    function collectRewards(IncentiveKey memory, uint256 id) external returns (uint256 reward, uint256 bonus) {
        require(!refuse, "incentive stopped");
        require(nfpm.isApprovedOrOwner(msg.sender, id), "Not approved for token");
        address owner = nfpm.ownerOf(id);
        reward = (block.timestamp - lastUpdate[id]) * 1e18;
        lastUpdate[id] = block.timestamp;
        uint64 buffer = poolFarmingBuffer[POOL];
        if (buffer == 0) buffer = defaultFarmingBuffer;
        bool forfeited =
            !isBufferExempt[owner] && block.timestamp < uint256(farms[id][INCENTIVE].enteredTimestamp) + buffer;
        rewards[forfeited ? address(0) : owner] += reward;
        bonus = 0;
    }
}

/// @notice Algebra Integral v1.2.3 farming forfeits rewards collected within a buffer of entering. Taking a farmed
/// position into the router must not collect them early: a flow that changes no liquidity (harvest, a quiet compound)
/// would forfeit rewards the user keeps by waiting.
contract AlgebraIntegralFarmingBufferTest is Test {
    V3UtilsRouter internal router;
    MockIntegralFarmNfpm internal inpfm;
    MockFarmingV123 internal center;
    address internal admin = makeAddr("admin");
    address internal alice = makeAddr("alice");

    function _setUpIntegral(uint64 buffer) internal {
        address d = makeAddr("deployer");
        vm.startPrank(d, d);
        router = new V3UtilsRouter();
        router.initialize(admin, d, d, address(new MockSwapRouter()), d, address(new MockWETH()), 0);
        vm.stopPrank();
        vm.startPrank(admin);
        router.setModule(CoreHarness.takeAndPutBack.selector, address(new CoreHarness()));
        router.setAdapter(
            address(inpfm = new MockIntegralFarmNfpm()), address(new AlgebraIntegralAdapter(new address[](0)))
        );
        vm.stopPrank();
        center = new MockFarmingV123(inpfm, buffer);
        inpfm.setCenter(address(center));
        inpfm.mint(alice, 7);
        inpfm.setFarmedIn(7, address(center));
        center.enter(7);
        vm.prank(alice);
        inpfm.setApprovalForAll(address(router), true);
    }

    function _custody() internal {
        vm.prank(alice);
        router.execute(abi.encodeCall(CoreHarness.takeAndPutBack, (address(inpfm), 7)));
        assertEq(inpfm.ownerOf(7), alice);
    }

    function _aliceCollects() internal {
        vm.prank(alice);
        center.collectRewards(IncentiveKey(address(0), address(0), address(0), 0), 7);
    }

    function test_insideBuffer_notCollected() public {
        _setUpIntegral(3 days);
        skip(2 days);
        _custody();
        assertEq(center.rewards(address(0)), 0, "nothing forfeited");
        skip(2 days);
        _aliceCollects();
        assertEq(center.rewards(alice), 4 days * 1e18, "alice keeps all 4 days");
    }

    function test_insidePoolBuffer_notCollected() public {
        _setUpIntegral(0);
        center.setPoolBuffer(3 days);
        skip(2 days);
        _custody();
        assertEq(center.rewards(address(0)), 0, "nothing forfeited");
    }

    function test_afterBuffer_collectedToOwner() public {
        _setUpIntegral(3 days);
        skip(4 days);
        _custody();
        assertEq(center.rewards(alice), 4 days * 1e18);
    }

    function test_exemptOwner_collectedInsideBuffer() public {
        _setUpIntegral(3 days);
        center.setExempt(alice, true);
        skip(2 days);
        _custody();
        assertEq(center.rewards(alice), 2 days * 1e18);
    }

    /// Reward bookkeeping never blocks a flow: a farming that refuses to collect (an ended or deactivated
    /// incentive) leaves the rewards where they are and the position is still taken.
    function test_collectRefused_custodyStillWorks() public {
        _setUpIntegral(0);
        center.setRefuse(true);
        skip(2 days);
        _custody();
        assertEq(center.rewards(alice), 0);
    }

    /// A farming center older than the buffer (no `eternalFarming()`) has no buffer: the rewards are collected.
    function test_noEternalFarmingGetter_collectedToOwner() public {
        _setUpIntegral(0);
        vm.mockCallRevert(address(center), abi.encodeWithSignature("eternalFarming()"), "");
        skip(2 days);
        _custody();
        assertEq(center.rewards(alice), 2 days * 1e18);
    }

    /// A farming with a buffer whose other getters fail: the rewards are left alone (collecting might forfeit them)
    /// and the position is still taken.
    function test_bufferGetterFails_notCollected() public {
        bytes[3] memory calls = [
            abi.encodeWithSignature("farms(uint256,bytes32)"),
            abi.encodeWithSignature("poolFarmingBuffer(address)"),
            abi.encodeWithSignature("isBufferExempt(address)")
        ];
        for (uint256 i; i < calls.length; ++i) {
            uint256 snap = vm.snapshotState();
            _setUpIntegral(3 days);
            vm.mockCallRevert(address(center), calls[i], "");
            skip(4 days);
            _custody();
            assertEq(center.rewards(alice) + center.rewards(address(0)), 0, "left in the farming");
            vm.revertToState(snap);
        }
    }

    /// A farming center whose deposit or incentive lookups fail, or answer short: nothing is collected and the
    /// position is still taken.
    function test_incentiveLookupFails_custodyStillWorks() public {
        _setUpIntegral(0);
        skip(2 days);
        uint256 snap = vm.snapshotState();
        vm.mockCallRevert(address(center), abi.encodeWithSignature("deposits(uint256)"), "");
        _custody();
        vm.revertToState(snap);
        vm.mockCallRevert(address(center), abi.encodeWithSelector(MockFarmingV123.incentiveKeys.selector), "");
        _custody();
        vm.revertToState(snap);
        vm.mockCall(address(center), abi.encodeWithSelector(MockFarmingV123.incentiveKeys.selector), abi.encode(1));
        _custody();
        vm.revertToState(snap);
        vm.mockCallRevert(address(inpfm), abi.encodeWithSignature("tokenFarmedIn(uint256)"), "");
        _custody();
        assertEq(center.rewards(alice), 0);
    }

    function test_noBuffer_collectedToOwner() public {
        _setUpIntegral(0);
        skip(2 days);
        _custody();
        assertEq(center.rewards(alice), 2 days * 1e18);
    }
}
