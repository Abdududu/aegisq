// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title AegisQ — post-quantum-ready smart accounts for AI agents on QMS
/// @notice AegisQ lets a human owner delegate narrowly-scoped authority to an
///         AI agent through session keys: per-key spend caps, target
///         allowlists, validity windows and instant revocation. Guardian
///         recovery protects the owner key, and the signature scheme is
///         pluggable so an account can rotate from ECDSA today to a
///         post-quantum verifier (e.g. ML-DSA / Falcon) as QMS finality and
///         wallet tooling mature — without changing the account address,
///         its assets, or its policies.
/// @dev Honest scope: the deployed verifier today is ECDSA. AegisQ does NOT
///      claim post-quantum signatures are live. It provides the signer
///      abstraction, rotation path and audit trail that make migration a
///      one-transaction upgrade instead of a fund migration.

interface ISignerVerifier {
    /// @notice Human-readable scheme name, e.g. "ECDSA-secp256k1" or "ML-DSA-65".
    function scheme() external view returns (string memory);

    /// @notice Verify `signature` over `digest` for the given public key blob.
    /// @dev `publicKey` is scheme-specific: a 20-byte address for ECDSA,
    ///      raw key bytes for post-quantum schemes.
    function verify(bytes32 digest, bytes calldata signature, bytes calldata publicKey)
        external
        view
        returns (bool);
}

/// @notice Default verifier shipped today: secp256k1 ECDSA.
contract ECDSAVerifier is ISignerVerifier {
    function scheme() external pure returns (string memory) {
        return "ECDSA-secp256k1";
    }

    function verify(bytes32 digest, bytes calldata signature, bytes calldata publicKey)
        external
        pure
        returns (bool)
    {
        if (signature.length != 65 || publicKey.length != 20) return false;
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := calldataload(signature.offset)
            s := calldataload(add(signature.offset, 32))
            v := byte(0, calldataload(add(signature.offset, 64)))
        }
        if (v < 27) v += 27;
        // Reject malleable signatures (EIP-2).
        if (uint256(s) > 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0) {
            return false;
        }
        address signer = ecrecover(digest, v, r, s);
        return signer != address(0) && signer == address(bytes20(publicKey));
    }
}

contract AegisAccount {
    // ------------------------------------------------------------------ types
    struct SessionKey {
        uint128 spendLimit; // cumulative native-token cap for this key
        uint128 spent; // cumulative native token spent so far
        uint64 validAfter; // unix seconds, 0 = immediately
        uint64 validUntil; // unix seconds, 0 = no expiry (discouraged)
        bool active;
        bool anyTarget; // true = allowlist bypass (owner opt-in only)
    }

    struct Recovery {
        address newOwner;
        uint64 executeAfter;
        uint32 approvals;
        bool active;
    }

    // ----------------------------------------------------------------- state
    address public owner;
    ISignerVerifier public signerVerifier;
    string public signerScheme;
    uint256 public nonce;
    uint256 public sessionKeyCount;
    uint256 public totalExecutedValue;
    uint256 public executionCount;

    address[] public guardians;
    mapping(address => bool) public isGuardian;
    uint32 public guardianThreshold;

    mapping(address => SessionKey) public sessionKeys;
    mapping(address => mapping(address => bool)) public sessionTargets;

    Recovery public recovery;
    mapping(address => bool) public recoveryApprovals;

    uint64 public constant RECOVERY_TIMELOCK = 48 hours;
    bytes4 internal constant EIP1271_MAGIC = 0x1626ba7e;

    // ---------------------------------------------------------------- events
    event AccountCreated(address indexed owner, address verifier, string scheme);
    event Executed(address indexed caller, address indexed target, uint256 value, bytes4 selector, uint256 nonce);
    event SessionKeyAdded(
        address indexed key, uint128 spendLimit, uint64 validAfter, uint64 validUntil, bool anyTarget
    );
    event SessionKeyRevoked(address indexed key);
    event SessionTargetSet(address indexed key, address indexed target, bool allowed);
    event GuardianAdded(address indexed guardian);
    event GuardianRemoved(address indexed guardian);
    event GuardianThresholdSet(uint32 threshold);
    event RecoveryInitiated(address indexed newOwner, uint64 executeAfter);
    event RecoveryApproved(address indexed guardian, uint32 approvals);
    event RecoveryExecuted(address indexed oldOwner, address indexed newOwner);
    event RecoveryCancelled(address indexed by);
    event SignerRotated(address indexed oldVerifier, address indexed newVerifier, string oldScheme, string newScheme);
    event OwnershipTransferred(address indexed oldOwner, address indexed newOwner);

    // ---------------------------------------------------------------- errors
    error NotOwner();
    error NotGuardian();
    error SessionInactive();
    error SessionNotYetValid();
    error SessionExpired();
    error TargetNotAllowed(address target);
    error SpendLimitExceeded(uint128 limit, uint128 spent, uint256 attempted);
    error CallFailed(bytes returnData);
    error ZeroAddress();
    error AlreadyGuardian();
    error NotAGuardian();
    error BadThreshold();
    error RecoveryNotActive();
    error RecoveryAlreadyActive();
    error RecoveryTimelockPending(uint64 executeAfter);
    error RecoveryThresholdNotMet(uint32 approvals, uint32 threshold);
    error AlreadyApproved();
    error LengthMismatch();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor(address _owner, address[] memory _guardians, uint32 _threshold, ISignerVerifier _verifier) {
        if (_owner == address(0) || address(_verifier) == address(0)) revert ZeroAddress();
        owner = _owner;
        signerVerifier = _verifier;
        signerScheme = _verifier.scheme();
        for (uint256 i = 0; i < _guardians.length; i++) {
            address g = _guardians[i];
            if (g == address(0)) revert ZeroAddress();
            if (isGuardian[g]) revert AlreadyGuardian();
            isGuardian[g] = true;
            guardians.push(g);
            emit GuardianAdded(g);
        }
        if (_guardians.length == 0) {
            if (_threshold != 0) revert BadThreshold();
        } else if (_threshold == 0 || _threshold > _guardians.length) {
            revert BadThreshold();
        }
        guardianThreshold = _threshold;
        emit AccountCreated(_owner, address(_verifier), signerScheme);
    }

    receive() external payable {}

    // ------------------------------------------------------------- execution
    /// @notice Execute a call as owner, or as a session key within its policy.
    function execute(address target, uint256 value, bytes calldata data) external returns (bytes memory) {
        if (msg.sender != owner) {
            SessionKey storage sk = sessionKeys[msg.sender];
            if (!sk.active) revert SessionInactive();
            if (sk.validAfter != 0 && block.timestamp < sk.validAfter) revert SessionNotYetValid();
            if (sk.validUntil != 0 && block.timestamp > sk.validUntil) revert SessionExpired();
            if (!sk.anyTarget && !sessionTargets[msg.sender][target]) revert TargetNotAllowed(target);
            uint256 newSpent = uint256(sk.spent) + value;
            if (newSpent > sk.spendLimit) revert SpendLimitExceeded(sk.spendLimit, sk.spent, value);
            sk.spent = uint128(newSpent);
        }
        return _call(target, value, data);
    }

    /// @notice Owner-only batch execution.
    function executeBatch(address[] calldata targets, uint256[] calldata values, bytes[] calldata datas)
        external
        onlyOwner
        returns (bytes[] memory results)
    {
        if (targets.length != values.length || targets.length != datas.length) revert LengthMismatch();
        results = new bytes[](targets.length);
        for (uint256 i = 0; i < targets.length; i++) {
            results[i] = _call(targets[i], values[i], datas[i]);
        }
    }

    function _call(address target, uint256 value, bytes calldata data) internal returns (bytes memory) {
        uint256 currentNonce = nonce++;
        executionCount++;
        totalExecutedValue += value;
        bytes4 selector = data.length >= 4 ? bytes4(data[:4]) : bytes4(0);
        (bool ok, bytes memory ret) = target.call{value: value}(data);
        if (!ok) revert CallFailed(ret);
        emit Executed(msg.sender, target, value, selector, currentNonce);
        return ret;
    }

    // ------------------------------------------------------------ session keys
    function addSessionKey(
        address key,
        uint128 spendLimit,
        uint64 validAfter,
        uint64 validUntil,
        bool anyTarget,
        address[] calldata targets
    ) external onlyOwner {
        if (key == address(0)) revert ZeroAddress();
        if (!sessionKeys[key].active) sessionKeyCount++;
        sessionKeys[key] = SessionKey({
            spendLimit: spendLimit,
            spent: 0,
            validAfter: validAfter,
            validUntil: validUntil,
            active: true,
            anyTarget: anyTarget
        });
        for (uint256 i = 0; i < targets.length; i++) {
            sessionTargets[key][targets[i]] = true;
            emit SessionTargetSet(key, targets[i], true);
        }
        emit SessionKeyAdded(key, spendLimit, validAfter, validUntil, anyTarget);
    }

    function revokeSessionKey(address key) external onlyOwner {
        if (!sessionKeys[key].active) revert SessionInactive();
        sessionKeys[key].active = false;
        sessionKeyCount--;
        emit SessionKeyRevoked(key);
    }

    function setSessionTarget(address key, address target, bool allowed) external onlyOwner {
        sessionTargets[key][target] = allowed;
        emit SessionTargetSet(key, target, allowed);
    }

    function remainingAllowance(address key) external view returns (uint128) {
        SessionKey storage sk = sessionKeys[key];
        if (!sk.active || sk.spent >= sk.spendLimit) return 0;
        return sk.spendLimit - sk.spent;
    }

    // --------------------------------------------------------------- guardians
    function guardianCount() external view returns (uint256) {
        return guardians.length;
    }

    function addGuardian(address guardian) external onlyOwner {
        if (guardian == address(0)) revert ZeroAddress();
        if (isGuardian[guardian]) revert AlreadyGuardian();
        isGuardian[guardian] = true;
        guardians.push(guardian);
        emit GuardianAdded(guardian);
    }

    function removeGuardian(address guardian) external onlyOwner {
        if (!isGuardian[guardian]) revert NotAGuardian();
        if (guardians.length - 1 < guardianThreshold) revert BadThreshold();
        isGuardian[guardian] = false;
        for (uint256 i = 0; i < guardians.length; i++) {
            if (guardians[i] == guardian) {
                guardians[i] = guardians[guardians.length - 1];
                guardians.pop();
                break;
            }
        }
        emit GuardianRemoved(guardian);
    }

    function setGuardianThreshold(uint32 threshold) external onlyOwner {
        if (threshold == 0 || threshold > guardians.length) revert BadThreshold();
        guardianThreshold = threshold;
        emit GuardianThresholdSet(threshold);
    }

    // ---------------------------------------------------------------- recovery
    function initiateRecovery(address newOwner) external {
        if (!isGuardian[msg.sender]) revert NotGuardian();
        if (newOwner == address(0)) revert ZeroAddress();
        if (recovery.active) revert RecoveryAlreadyActive();
        recovery = Recovery({
            newOwner: newOwner,
            executeAfter: uint64(block.timestamp) + RECOVERY_TIMELOCK,
            approvals: 1,
            active: true
        });
        recoveryApprovals[msg.sender] = true;
        emit RecoveryInitiated(newOwner, recovery.executeAfter);
        emit RecoveryApproved(msg.sender, 1);
    }

    function approveRecovery() external {
        if (!isGuardian[msg.sender]) revert NotGuardian();
        if (!recovery.active) revert RecoveryNotActive();
        if (recoveryApprovals[msg.sender]) revert AlreadyApproved();
        recoveryApprovals[msg.sender] = true;
        recovery.approvals++;
        emit RecoveryApproved(msg.sender, recovery.approvals);
    }

    function executeRecovery() external {
        if (!recovery.active) revert RecoveryNotActive();
        if (block.timestamp < recovery.executeAfter) revert RecoveryTimelockPending(recovery.executeAfter);
        if (recovery.approvals < guardianThreshold) {
            revert RecoveryThresholdNotMet(recovery.approvals, guardianThreshold);
        }
        address oldOwner = owner;
        owner = recovery.newOwner;
        _clearRecovery();
        emit RecoveryExecuted(oldOwner, owner);
        emit OwnershipTransferred(oldOwner, owner);
    }

    function cancelRecovery() external onlyOwner {
        if (!recovery.active) revert RecoveryNotActive();
        _clearRecovery();
        emit RecoveryCancelled(msg.sender);
    }

    function _clearRecovery() internal {
        for (uint256 i = 0; i < guardians.length; i++) {
            recoveryApprovals[guardians[i]] = false;
        }
        delete recovery;
    }

    // ------------------------------------------------------------ signer rotation
    /// @notice Rotate the signature scheme verifier. This is the post-quantum
    ///         migration path: point the account at an ML-DSA/Falcon verifier
    ///         when one is audited and available on QMS. Address, assets,
    ///         session keys and guardians are untouched.
    function rotateSignerVerifier(ISignerVerifier newVerifier) external onlyOwner {
        if (address(newVerifier) == address(0)) revert ZeroAddress();
        string memory oldScheme = signerScheme;
        address oldVerifier = address(signerVerifier);
        signerVerifier = newVerifier;
        signerScheme = newVerifier.scheme();
        emit SignerRotated(oldVerifier, address(newVerifier), oldScheme, signerScheme);
    }

    /// @notice Verify a signature through the currently configured scheme.
    function validateSignature(bytes32 digest, bytes calldata signature, bytes calldata publicKey)
        external
        view
        returns (bool)
    {
        return signerVerifier.verify(digest, signature, publicKey);
    }

    /// @notice EIP-1271 contract signature check against the owner key.
    function isValidSignature(bytes32 hash, bytes calldata signature) external view returns (bytes4) {
        bool ok = signerVerifier.verify(hash, signature, abi.encodePacked(owner));
        return ok ? EIP1271_MAGIC : bytes4(0xffffffff);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        if (newOwner == address(0)) revert ZeroAddress();
        address oldOwner = owner;
        owner = newOwner;
        emit OwnershipTransferred(oldOwner, newOwner);
    }
}

/// @notice CREATE2 factory so account addresses are counterfactual and stable
///         across signer-scheme rotations.
contract AegisAccountFactory {
    address[] public allAccounts;
    mapping(address => address[]) public accountsOf;

    event AccountDeployed(address indexed account, address indexed owner, bytes32 salt);

    function createAccount(
        address owner,
        address[] calldata guardians,
        uint32 threshold,
        ISignerVerifier verifier,
        bytes32 salt
    ) external returns (address account) {
        bytes32 finalSalt = keccak256(abi.encodePacked(msg.sender, salt));
        account = address(new AegisAccount{salt: finalSalt}(owner, guardians, threshold, verifier));
        allAccounts.push(account);
        accountsOf[owner].push(account);
        emit AccountDeployed(account, owner, salt);
    }

    function predictAddress(
        address creator,
        address owner,
        address[] calldata guardians,
        uint32 threshold,
        ISignerVerifier verifier,
        bytes32 salt
    ) external view returns (address) {
        bytes32 finalSalt = keccak256(abi.encodePacked(creator, salt));
        bytes memory bytecode = abi.encodePacked(
            type(AegisAccount).creationCode, abi.encode(owner, guardians, threshold, verifier)
        );
        return address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), finalSalt, keccak256(bytecode))))));
    }

    function accountCount() external view returns (uint256) {
        return allAccounts.length;
    }

    function accountsOfCount(address owner) external view returns (uint256) {
        return accountsOf[owner].length;
    }
}

/// @notice Harmless demo target so session-key executions are visible on-chain.
contract DemoTarget {
    uint256 public pings;
    address public lastCaller;
    uint256 public totalReceived;
    string public lastMessage;

    event Pinged(address indexed caller, uint256 value, string message, uint256 totalPings);

    function ping(string calldata message) external payable returns (uint256) {
        pings++;
        lastCaller = msg.sender;
        totalReceived += msg.value;
        lastMessage = message;
        emit Pinged(msg.sender, msg.value, message, pings);
        return pings;
    }
}
