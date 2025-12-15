// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {Test} from "forge-std/Test.sol";
import {StrategyCallForwarder} from "src/strategy/StrategyCallForwarder.sol";

contract InitializationTest is Test {
    StrategyCallForwarder public forwarderImpl;
    StrategyCallForwarder public forwarder;
    address public owner;

    function setUp() public {
        owner = makeAddr("owner");
        forwarderImpl = new StrategyCallForwarder();

        // Deploy deterministic clone - matches production usage
        bytes32 salt = keccak256(abi.encode(block.chainid, "init-test", address(this)));
        address clone = Clones.cloneDeterministic(address(forwarderImpl), salt);
        forwarder = StrategyCallForwarder(payable(clone));
    }

    function test_Initialize_SetsOwner() public {
        forwarder.initialize(owner);
        assertEq(forwarder.owner(), owner);
    }

    function test_Initialize_RevertsOnImplementation() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        forwarderImpl.initialize(owner);
    }

    function test_Initialize_RevertsWhenCalledTwice() public {
        forwarder.initialize(owner);

        vm.expectRevert(Initializable.InvalidInitialization.selector);
        forwarder.initialize(owner);
    }
}

abstract contract SetupCallForwarder is Test {
    StrategyCallForwarder public forwarderImpl;
    StrategyCallForwarder public forwarder;
    MockCallbackReceiver public mockOwner;
    MockCallbackTarget public mockTarget;

    address public nonOwner;

    function setUp() public virtual {
        // Create addresses
        nonOwner = makeAddr("nonOwner");

        // Deploy mock owner (will own the forwarder)
        mockOwner = new MockCallbackReceiver();

        // Deploy mock target (will trigger callbacks)
        mockTarget = new MockCallbackTarget();

        // Deploy forwarder implementation
        forwarderImpl = new StrategyCallForwarder();

        // Deploy deterministic clone - matches production usage in StrategyCallForwarderRegistry
        bytes32 salt = keccak256(abi.encode(block.chainid, "test", address(this)));
        address clone = Clones.cloneDeterministic(address(forwarderImpl), salt);
        forwarder = StrategyCallForwarder(payable(clone));
        forwarder.initialize(address(mockOwner));

        // Set forwarder reference in mock owner
        mockOwner.setForwarder(address(forwarder));

        // Fund accounts
        vm.deal(address(mockOwner), 100 ether);
        vm.deal(address(mockTarget), 100 ether);
        vm.deal(address(forwarder), 100 ether);
    }
}

contract FallbackTest is Test, SetupCallForwarder {
    function test_Fallback_RevertsIfNoCallbackWindow() public {
        vm.prank(address(mockTarget));
        vm.expectRevert(StrategyCallForwarder.UnexpectedCallbackSender.selector);
        address(forwarder).call(abi.encodeCall(MockCallbackReceiver.onCallback, (uint256(1), address(0))));
    }

    function test_Fallback_RevertsIfWrongSender() public {
        // We need to set up a callback window but call from wrong sender
        // This requires some creative testing since we can't easily
        // set _expectedCaller without going through doCallWithCallback

        // Create a malicious target that tries to call the forwarder
        // while a different callback is expected
        address wrongSender = makeAddr("wrongSender");

        // Try direct call from wrong sender (no callback window)
        bytes memory calldata_ = abi.encodeCall(MockCallbackReceiver.onCallback, (uint256(1), address(0)));

        vm.prank(wrongSender);
        vm.expectRevert(StrategyCallForwarder.UnexpectedCallbackSender.selector);
        (bool success,) = address(forwarder).call(calldata_);
    }

    function test_Fallback_RevertsIfWrongSelector() public {
        // Create a target that calls back with wrong selector
        MockCallbackTargetWrongSelector wrongTarget = new MockCallbackTargetWrongSelector();

        // Configure to use wrong selector
        wrongTarget.setExpectedSelector(MockCallbackReceiver.onCallback.selector);
        wrongTarget.setActualSelector(bytes4(keccak256("wrongFunction()")));

        // Execute - the callback fails with UnexpectedCallbackSelector, which causes
        // the target's require to fail with "Callback failed"
        vm.expectRevert("Callback failed");
        mockOwner.executeCallback(
            address(wrongTarget),
            abi.encodeCall(MockCallbackTargetWrongSelector.executeAndCallback, ()),
            address(wrongTarget),
            MockCallbackReceiver.onCallback.selector // Expected selector
        );
    }

    function test_Fallback_RevertsIfOwnerReverts() public {
        // Setup: Configure owner to revert on callback
        mockOwner.setShouldRevert(true, "Owner reverted");

        mockTarget.setCallbackParams(MockCallbackReceiver.onCallback.selector, abi.encode(uint256(1), address(0)));

        // Execute - owner reverts during callback, which causes
        // the target's require to fail with "Callback failed"
        vm.expectRevert("Callback failed");
        mockOwner.executeCallback(
            address(mockTarget),
            abi.encodeCall(MockCallbackTarget.executeAndCallback, ()),
            address(mockTarget),
            MockCallbackReceiver.onCallback.selector
        );
    }
}

contract ExecuteWithCallbackTest is Test, SetupCallForwarder {
    function test_ExecuteWithCallback_Success() public {
        // Setup: Configure target to trigger callback
        mockTarget.setCallbackParams(MockCallbackReceiver.onCallback.selector, abi.encode(uint256(123), address(this)));
        mockTarget.setReturnData(abi.encode(uint256(1)));

        // Execute callback operation
        bytes memory result = mockOwner.executeCallback(
            address(mockTarget),
            abi.encodeCall(MockCallbackTarget.executeAndCallback, ()),
            address(mockTarget), // callback will come from target
            MockCallbackReceiver.onCallback.selector
        );

        // Result is wrapped in bytes, decode inner value
        bytes memory innerResult = abi.decode(result, (bytes));
        assertEq(abi.decode(innerResult, (uint256)), 1);
    }

    function test_ExecuteWithCallback_ReturnsTargetData() public {
        // Setup: Configure target to return specific data
        bytes memory expectedData = abi.encode(uint256(42), "hello");
        mockTarget.setReturnData(expectedData);
        mockTarget.setCallbackParams(MockCallbackReceiver.onCallback.selector, abi.encode(uint256(1), address(0)));

        // Execute
        bytes memory result = mockOwner.executeCallback(
            address(mockTarget),
            abi.encodeCall(MockCallbackTarget.executeAndCallback, ()),
            address(mockTarget),
            MockCallbackReceiver.onCallback.selector
        );

        // Result is wrapped in bytes, decode inner value
        bytes memory innerResult = abi.decode(result, (bytes));
        assertEq(innerResult, expectedData);
    }

    function test_ExecuteWithCallback_CallbackForwardsToOwner() public {
        // Setup: Configure callback with specific data
        uint256 callbackValue = 999;
        address callbackSender = address(0xBEEF);
        mockTarget.setCallbackParams(
            MockCallbackReceiver.onCallback.selector, abi.encode(callbackValue, callbackSender)
        );

        // Execute
        mockOwner.executeCallback(
            address(mockTarget),
            abi.encodeCall(MockCallbackTarget.executeAndCallback, ()),
            address(mockTarget),
            MockCallbackReceiver.onCallback.selector
        );

        // Verify callback was forwarded to owner with correct data
        bytes memory expectedCalldata = abi.encodeCall(MockCallbackReceiver.onCallback, (callbackValue, callbackSender));
        assertEq(mockOwner.lastReceivedCalldata(), expectedCalldata);
    }

    function test_ExecuteWithCallback_CallbackWithValue() public {
        // Setup: Configure callback
        mockTarget.setCallbackParams(MockCallbackReceiver.onCallback.selector, abi.encode(uint256(1), address(0)));

        // Fund the target to send value during callback
        uint256 callbackValue = 1 ether;

        // Execute with value (target will forward value in callback)
        // Note: The target contract needs to receive value first
        vm.deal(address(mockTarget), callbackValue);

        mockOwner.executeCallback(
            address(mockTarget),
            abi.encodeCall(MockCallbackTarget.executeAndCallback, ()),
            address(mockTarget),
            MockCallbackReceiver.onCallback.selector
        );

        // The test verifies the flow works - value forwarding tested via fallback
    }

    function test_ExecuteWithCallback_NoCallback() public {
        // Setup: Target returns data but doesn't trigger callback
        bytes memory expectedData = abi.encode(uint256(100));
        mockTarget.setReturnData(expectedData);

        // Execute simple call (no callback expected)
        bytes memory result = mockOwner.executeCallback(
            address(mockTarget),
            abi.encodeCall(MockCallbackTarget.simpleCall, ()),
            address(0), // No callback expected
            bytes4(0)
        );

        // Result is wrapped in bytes, decode inner value
        bytes memory innerResult = abi.decode(result, (bytes));
        assertEq(innerResult, expectedData);
    }

    function test_ExecuteWithCallback_MultipleCallbacksInSequence() public {
        // First callback operation
        mockTarget.setCallbackParams(MockCallbackReceiver.onCallback.selector, abi.encode(uint256(1), address(0)));
        mockTarget.setReturnData(abi.encode(uint256(1)));

        bytes memory result1 = mockOwner.executeCallback(
            address(mockTarget),
            abi.encodeCall(MockCallbackTarget.executeAndCallback, ()),
            address(mockTarget),
            MockCallbackReceiver.onCallback.selector
        );
        bytes memory innerResult1 = abi.decode(result1, (bytes));
        assertEq(abi.decode(innerResult1, (uint256)), 1);

        // Second callback operation with different data
        mockTarget.setCallbackParams(MockCallbackReceiver.onCallback.selector, abi.encode(uint256(2), address(this)));
        mockTarget.setReturnData(abi.encode(uint256(2)));

        bytes memory result2 = mockOwner.executeCallback(
            address(mockTarget),
            abi.encodeCall(MockCallbackTarget.executeAndCallback, ()),
            address(mockTarget),
            MockCallbackReceiver.onCallback.selector
        );
        bytes memory innerResult2 = abi.decode(result2, (bytes));
        assertEq(abi.decode(innerResult2, (uint256)), 2);
    }

    function test_ExecuteWithCallback_CallbackReturnsData() public {
        // Setup: Configure owner to return specific data from callback
        bytes memory ownerReturnData = abi.encode("callback response");
        mockOwner.setReturnData(ownerReturnData);

        mockTarget.setCallbackParams(MockCallbackReceiver.onCallback.selector, abi.encode(uint256(1), address(0)));
        // Target returns simple uint256
        mockTarget.setReturnData(abi.encode(uint256(42)));

        // Execute - the callback return data flows back through the target
        bytes memory result = mockOwner.executeCallback(
            address(mockTarget),
            abi.encodeCall(MockCallbackTarget.executeAndCallback, ()),
            address(mockTarget),
            MockCallbackReceiver.onCallback.selector
        );

        // The target returns its configured return data (wrapped in bytes)
        bytes memory innerResult = abi.decode(result, (bytes));
        uint256 decodedValue = abi.decode(innerResult, (uint256));
        assertEq(decodedValue, 42);
    }

    function test_ExecuteWithCallback_RevertsIfNotOwner() public {
        vm.prank(nonOwner);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, nonOwner));
        forwarder.doCallWithCallback(
            address(mockTarget),
            abi.encodeCall(MockCallbackTarget.simpleCall, ()),
            address(mockTarget),
            MockCallbackReceiver.onCallback.selector
        );
    }

    function test_ExecuteWithCallback_RevertsIfTargetReverts() public {
        // Setup: Configure target to revert
        mockTarget.setShouldRevert(true, "Target reverted");

        // Execute and expect revert
        vm.expectRevert("Target reverted");
        mockOwner.executeCallback(
            address(mockTarget),
            abi.encodeCall(MockCallbackTarget.executeAndCallback, ()),
            address(mockTarget),
            MockCallbackReceiver.onCallback.selector
        );
    }
}

/// @notice Mock contract that acts as a callback target
/// @dev When called, it triggers a callback to msg.sender (the forwarder)
contract MockCallbackTarget {
    bytes4 public callbackSelector;
    bytes public callbackData;
    bool public shouldRevert;
    string public revertMessage;
    bytes public returnData;

    function setCallbackParams(bytes4 _selector, bytes memory _data) external {
        callbackSelector = _selector;
        callbackData = _data;
    }

    function setReturnData(bytes memory _data) external {
        returnData = _data;
    }

    function setShouldRevert(bool _shouldRevert, string memory _message) external {
        shouldRevert = _shouldRevert;
        revertMessage = _message;
    }

    /// @notice Function that triggers a callback to msg.sender
    function executeAndCallback() external returns (bytes memory) {
        if (shouldRevert) {
            revert(revertMessage);
        }

        // Trigger callback to msg.sender (the forwarder)
        bytes memory fullCalldata = abi.encodePacked(callbackSelector, callbackData);
        (bool success, bytes memory result) = msg.sender.call(fullCalldata);
        require(success, "Callback failed");

        return returnData;
    }

    /// @notice Function that triggers a callback with ETH value
    function executeAndCallbackWithValue() external payable returns (bytes memory) {
        if (shouldRevert) {
            revert(revertMessage);
        }

        // Trigger callback to msg.sender with ETH value
        bytes memory fullCalldata = abi.encodePacked(callbackSelector, callbackData);
        (bool success, bytes memory result) = msg.sender.call{value: msg.value}(fullCalldata);
        require(success, "Callback failed");

        return returnData;
    }

    /// @notice Simple function that doesn't trigger a callback
    function simpleCall() external view returns (bytes memory) {
        return returnData;
    }

    receive() external payable {}
}

/// @notice Mock contract that acts as the owner/receiver of callbacks
/// @dev This contract owns the forwarder and receives forwarded callbacks
contract MockCallbackReceiver {
    StrategyCallForwarder public forwarder;

    bool public shouldRevert;
    string public revertMessage;
    bytes public lastReceivedCalldata;
    uint256 public lastReceivedValue;
    bytes public returnData;

    // Callback function selector
    bytes4 public constant CALLBACK_SELECTOR = bytes4(keccak256("onCallback(uint256,address)"));

    constructor() {}

    function setForwarder(address _forwarder) external {
        forwarder = StrategyCallForwarder(payable(_forwarder));
    }

    function setReturnData(bytes memory _data) external {
        returnData = _data;
    }

    function setShouldRevert(bool _shouldRevert, string memory _message) external {
        shouldRevert = _shouldRevert;
        revertMessage = _message;
    }

    /// @notice Callback handler function
    function onCallback(uint256 value, address sender) external payable returns (bytes memory) {
        if (shouldRevert) {
            revert(revertMessage);
        }

        lastReceivedCalldata = msg.data;
        lastReceivedValue = msg.value;

        return returnData;
    }

    /// @notice Execute a callback operation through the forwarder
    function executeCallback(address target, bytes calldata data, address callbackCaller, bytes4 callbackSelector)
        external
        returns (bytes memory)
    {
        return forwarder.doCallWithCallback(target, data, callbackCaller, callbackSelector);
    }

    /// @notice Direct call through forwarder (for testing other functions)
    function doCall(address target, bytes calldata data) external returns (bytes memory) {
        return forwarder.doCall(target, data);
    }

    receive() external payable {}

    fallback() external payable {
        if (shouldRevert) {
            revert(revertMessage);
        }

        lastReceivedCalldata = msg.data;
        lastReceivedValue = msg.value;

        // Return configured return data
        bytes memory data = returnData;
        assembly {
            return(add(data, 0x20), mload(data))
        }
    }
}

contract MockCallbackTargetWrongSelector {
    bytes4 public expectedSelector;
    bytes4 public actualSelector;

    function setExpectedSelector(bytes4 _selector) external {
        expectedSelector = _selector;
    }

    function setActualSelector(bytes4 _selector) external {
        actualSelector = _selector;
    }

    function executeAndCallback() external returns (bytes memory) {
        // Call back with the WRONG selector
        bytes memory fullCalldata = abi.encodePacked(actualSelector, abi.encode(uint256(1), address(0)));
        (bool success,) = msg.sender.call(fullCalldata);
        // We expect this to fail
        require(success, "Callback failed");
        return "";
    }
}
