// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "@openzeppelin/contracts/access/AccessControl.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/**
 * @title  LiquidityVault
 * @notice Core vault for Vultra-Node intelligent liquidity protection.
 *         Holds ERC-20 VLT tokens, enforces percentage-based withdrawal caps,
 *         rate-limiting, and a Guardian-triggered freeze mechanism.
 */
contract LiquidityVault is AccessControl, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ─── Roles ───────────────────────────────────────────────────────────────
    bytes32 public constant GUARDIAN_ROLE = keccak256("GUARDIAN_ROLE");

    // ─── Immutables ──────────────────────────────────────────────────────────
    IERC20 public immutable token;

    // ─── State ───────────────────────────────────────────────────────────────
    mapping(address => uint256) public balances;
    uint256 public totalDeposits;

    bool   public frozen;
    uint256 public frozenAt;
    uint256 public freezeDuration;
    uint256 public maxWithdrawBps; // basis points (3000 = 30%)

    // Withdrawal rate-tracking per user
    mapping(address => uint256) public lastWithdrawTime;
    mapping(address => uint256) public withdrawCount60s;

    // ─── Events (monitoring-engine compatible) ───────────────────────────────
    event Deposit(address indexed user, uint256 amount, uint256 newBalance);
    event Withdraw(address indexed user, uint256 amount, uint256 newBalance);
    event Freeze(address indexed triggeredBy, uint256 at, string reason);
    event Unfreeze(address indexed triggeredBy, uint256 at);
    event EmergencyUnfreeze(address indexed admin, uint256 at);

    // Enhanced security events
    event SuspiciousActivity(address indexed user, uint256 withdrawCount, uint256 amount);
    event MaxWithdrawBpsUpdated(uint256 oldBps, uint256 newBps);
    event FreezeDurationUpdated(uint256 oldDuration, uint256 newDuration);

    // ─── Errors ──────────────────────────────────────────────────────────────
    error VaultIsFrozen();
    error VaultNotFrozen();
    error TimeLockActive(uint256 remaining);
    error ZeroAmount();
    error InsufficientBalance(uint256 requested, uint256 available);
    error ExceedsMaxWithdraw(uint256 requested, uint256 maxAllowed);

    // ─── Constructor ─────────────────────────────────────────────────────────
    constructor(
        address _token,
        address _admin,
        address _guardian,
        uint256 _freezeDuration,
        uint256 _maxWithdrawBps
    ) {
        require(_token   != address(0), "Invalid token");
        require(_admin   != address(0), "Invalid admin");
        require(_guardian != address(0), "Invalid guardian");
        require(_maxWithdrawBps <= 10_000, "BPS > 100%");

        token = IERC20(_token);
        freezeDuration = _freezeDuration;
        maxWithdrawBps = _maxWithdrawBps;

        _grantRole(DEFAULT_ADMIN_ROLE, _admin);
        _grantRole(GUARDIAN_ROLE, _guardian);
    }

    // ─── Modifiers ───────────────────────────────────────────────────────────
    modifier whenNotFrozen() {
        if (frozen) revert VaultIsFrozen();
        _;
    }
    modifier whenFrozen() {
        if (!frozen) revert VaultNotFrozen();
        _;
    }

    // ─── User Functions ──────────────────────────────────────────────────────

    function deposit(uint256 amount) external nonReentrant whenNotFrozen {
        if (amount == 0) revert ZeroAmount();
        token.safeTransferFrom(msg.sender, address(this), amount);
        balances[msg.sender] += amount;
        totalDeposits += amount;
        emit Deposit(msg.sender, amount, balances[msg.sender]);
    }

    function withdraw(uint256 amount) external nonReentrant whenNotFrozen {
        if (amount == 0) revert ZeroAmount();
        if (amount > balances[msg.sender])
            revert InsufficientBalance(amount, balances[msg.sender]);

        // Percentage cap
        if (totalDeposits > 0) {
            uint256 maxAllowed = (totalDeposits * maxWithdrawBps) / 10_000;
            if (amount > maxAllowed)
                revert ExceedsMaxWithdraw(amount, maxAllowed);
        }

        // Rate-limiting: track withdrawals per 60s window
        if (block.timestamp - lastWithdrawTime[msg.sender] < 60) {
            withdrawCount60s[msg.sender]++;
        } else {
            withdrawCount60s[msg.sender] = 1;
        }
        lastWithdrawTime[msg.sender] = block.timestamp;

        // Flag suspicious rapid withdrawals
        if (withdrawCount60s[msg.sender] > 3) {
            emit SuspiciousActivity(msg.sender, withdrawCount60s[msg.sender], amount);
        }

        balances[msg.sender] -= amount;
        totalDeposits -= amount;
        token.safeTransfer(msg.sender, amount);

        emit Withdraw(msg.sender, amount, balances[msg.sender]);
    }

    // ─── Security Functions ──────────────────────────────────────────────────

    function freeze(string calldata reason) external onlyRole(GUARDIAN_ROLE) {
        if (frozen) return; // idempotent
        frozen = true;
        frozenAt = block.timestamp;
        emit Freeze(msg.sender, block.timestamp, reason);
    }

    function unfreeze() external onlyRole(DEFAULT_ADMIN_ROLE) whenFrozen {
        uint256 elapsed = block.timestamp - frozenAt;
        if (elapsed < freezeDuration)
            revert TimeLockActive(freezeDuration - elapsed);
        frozen = false;
        emit Unfreeze(msg.sender, block.timestamp);
    }

    function emergencyUnfreeze() external onlyRole(DEFAULT_ADMIN_ROLE) whenFrozen {
        frozen = false;
        emit Unfreeze(msg.sender, block.timestamp);          // engine catches this
        emit EmergencyUnfreeze(msg.sender, block.timestamp);  // audit trail
    }

    // ─── Admin Configuration ─────────────────────────────────────────────────

    function setMaxWithdrawBps(uint256 newBps) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(newBps <= 10_000, "BPS > 100%");
        emit MaxWithdrawBpsUpdated(maxWithdrawBps, newBps);
        maxWithdrawBps = newBps;
    }

    function setFreezeDuration(uint256 newDuration) external onlyRole(DEFAULT_ADMIN_ROLE) {
        emit FreezeDurationUpdated(freezeDuration, newDuration);
        freezeDuration = newDuration;
    }

    // ─── View Functions ──────────────────────────────────────────────────────

    function timeLockRemaining() external view returns (uint256) {
        if (!frozen) return 0;
        uint256 elapsed = block.timestamp - frozenAt;
        if (elapsed >= freezeDuration) return 0;
        return freezeDuration - elapsed;
    }

    function maxWithdrawAmount() external view returns (uint256) {
        if (totalDeposits == 0) return 0;
        return (totalDeposits * maxWithdrawBps) / 10_000;
    }
}
