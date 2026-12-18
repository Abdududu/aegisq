// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {AegisAccount, AegisAccountFactory, ECDSAVerifier, DemoTarget, ISignerVerifier} from "../contracts/AegisQ.sol";

interface Vm {
    function prank(address) external;
    function warp(uint256) external;
    function deal(address, uint256) external;
    function sign(uint256, bytes32) external returns (uint8, bytes32, bytes32);
    function addr(uint256) external returns (address);
    function expectRevert() external;
}

/// @dev Minimal test harness (no forge-std dependency) so the suite runs
///      anywhere Foundry runs, with zero network fetches.
contract AegisQTest {
    Vm internal constant vm = Vm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    ECDSAVerifier internal verifier;
    AegisAccountFactory internal factory;
    AegisAccount internal account;
    DemoTarget internal demo;

    address internal owner = address(0xA11CE);
    address internal agent = address(0xA6E17);
    address internal guardian1 = address(0x6A1);
    address internal guardian2 = address(0x6A2);
    address internal stranger = address(0xBAD);

    function setUp() public {
        verifier = new ECDSAVerifier();
        factory = new AegisAccountFactory();
        demo = new DemoTarget();
        address[] memory guardians = new address[](2);
        guardians[0] = guardian1;
        guardians[1] = guardian2;
        address predicted = factory.predictAddress(address(this), owner, guardians, 2, verifier, bytes32(uint256(1)));
        address deployed = factory.createAccount(owner, guardians, 2, verifier, bytes32(uint256(1)));
        require(predicted == deployed, "CREATE2 prediction mismatch");
        account = AegisAccount(payable(deployed));
        vm.deal(address(account), 10 ether);
    }

    function _addAgent(uint128 limit, uint64 validUntil) internal {
        address[] memory targets = new address[](1);
        targets[0] = address(demo);
        vm.prank(owner);
        account.addSessionKey(agent, limit, 0, validUntil, false, targets);
    }

    function testFactoryRegistry() public view {
        require(factory.accountCount() == 1, "count");
        require(factory.accountsOfCount(owner) == 1, "owner count");
        require(account.owner() == owner, "owner");
        require(account.guardianCount() == 2, "guardians");
        require(keccak256(bytes(account.signerScheme())) == keccak256(bytes("ECDSA-secp256k1")), "scheme");
    }

    function testOwnerExecute() public {
        vm.prank(owner);
        account.execute(address(demo), 0.1 ether, abi.encodeCall(DemoTarget.ping, ("owner")));
        require(demo.pings() == 1, "pings");
        require(demo.lastCaller() == address(account), "caller is account");
        require(account.executionCount() == 1, "exec count");
    }

    function testSessionKeyWithinPolicy() public {
        _addAgent(0.5 ether, uint64(block.timestamp + 1 days));
        vm.prank(agent);
        account.execute(address(demo), 0.2 ether, abi.encodeCall(DemoTarget.ping, ("agent")));
        require(account.remainingAllowance(agent) == 0.3 ether, "allowance");
        require(demo.pings() == 1, "pings");
    }

    function testSessionKeySpendLimitEnforced() public {
        _addAgent(0.5 ether, uint64(block.timestamp + 1 days));
        vm.prank(agent);
        account.execute(address(demo), 0.4 ether, abi.encodeCall(DemoTarget.ping, ("a")));
        vm.prank(agent);
        vm.expectRevert();
        account.execute(address(demo), 0.2 ether, abi.encodeCall(DemoTarget.ping, ("b")));
    }

    function testSessionKeyAllowlistEnforced() public {
        _addAgent(1 ether, uint64(block.timestamp + 1 days));
        DemoTarget other = new DemoTarget();
        vm.prank(agent);
        vm.expectRevert();
        account.execute(address(other), 0, abi.encodeCall(DemoTarget.ping, ("nope")));
    }

    function testSessionKeyExpiryEnforced() public {
        _addAgent(1 ether, uint64(block.timestamp + 1 hours));
        vm.warp(block.timestamp + 2 hours);
        vm.prank(agent);
        vm.expectRevert();
        account.execute(address(demo), 0, abi.encodeCall(DemoTarget.ping, ("late")));
    }

    function testSessionKeyRevocation() public {
        _addAgent(1 ether, uint64(block.timestamp + 1 days));
        vm.prank(owner);
        account.revokeSessionKey(agent);
        require(account.sessionKeyCount() == 0, "count after revoke");
        vm.prank(agent);
        vm.expectRevert();
        account.execute(address(demo), 0, abi.encodeCall(DemoTarget.ping, ("revoked")));
    }

    function testStrangerCannotExecute() public {
        vm.prank(stranger);
        vm.expectRevert();
        account.execute(address(demo), 0, abi.encodeCall(DemoTarget.ping, ("stranger")));
    }

    function testStrangerCannotAddSessionKey() public {
        address[] memory targets = new address[](0);
        vm.prank(stranger);
        vm.expectRevert();
        account.addSessionKey(stranger, 1 ether, 0, 0, true, targets);
    }

    function testGuardianRecoveryFlow() public {
        address newOwner = address(0xCAFE);
        vm.prank(guardian1);
        account.initiateRecovery(newOwner);
        // Timelock blocks early execution even before threshold is met.
        vm.expectRevert();
        account.executeRecovery();
        vm.prank(guardian2);
        account.approveRecovery();
        vm.warp(block.timestamp + 48 hours + 1);
        account.executeRecovery();
        require(account.owner() == newOwner, "recovered owner");
    }

    function testRecoveryThresholdEnforced() public {
        vm.prank(guardian1);
        account.initiateRecovery(address(0xCAFE));
        vm.warp(block.timestamp + 48 hours + 1);
        vm.expectRevert(); // only 1 of 2 approvals
        account.executeRecovery();
    }

    function testOwnerCanCancelRecovery() public {
        vm.prank(guardian1);
        account.initiateRecovery(address(0xCAFE));
        vm.prank(owner);
        account.cancelRecovery();
        vm.warp(block.timestamp + 49 hours);
        vm.expectRevert();
        account.executeRecovery();
        require(account.owner() == owner, "owner unchanged");
    }

    function testSignerRotation() public {
        ECDSAVerifier next = new ECDSAVerifier();
        vm.prank(owner);
        account.rotateSignerVerifier(next);
        require(address(account.signerVerifier()) == address(next), "rotated");
    }

    function testEip1271AndValidateSignature() public {
        uint256 pk = 0xB0B;
        address signer = vm.addr(pk);
        vm.prank(owner);
        account.transferOwnership(signer);
        bytes32 digest = keccak256("aegisq demo");
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        bytes memory sig = abi.encodePacked(r, s, v);
        require(account.isValidSignature(digest, sig) == bytes4(0x1626ba7e), "1271 magic");
        require(account.validateSignature(digest, sig, abi.encodePacked(signer)), "validate");
        require(!account.validateSignature(keccak256("other"), sig, abi.encodePacked(signer)), "wrong digest");
    }

    function testBatchExecute() public {
        address[] memory targets = new address[](2);
        uint256[] memory values = new uint256[](2);
        bytes[] memory datas = new bytes[](2);
        targets[0] = address(demo);
        targets[1] = address(demo);
        values[0] = 0.1 ether;
        values[1] = 0.1 ether;
        datas[0] = abi.encodeCall(DemoTarget.ping, ("one"));
        datas[1] = abi.encodeCall(DemoTarget.ping, ("two"));
        vm.prank(owner);
        account.executeBatch(targets, values, datas);
        require(demo.pings() == 2, "batch pings");
        require(account.totalExecutedValue() == 0.2 ether, "total value");
    }
}
