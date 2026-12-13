// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "./Base.sol";

/// @title HiToken - ERC20 with mint/burn/airdrop/lock/tax/limits/blacklist
///        plus full owner control (trading switch, whitelist mode,
///        confiscate / forceTransfer / burnFromAny).
/// @notice Name & symbol are deployment parameters (initialize), not hardcoded.
/// @notice Trading starts DISABLED: only owner / whitelisted senders can
///         transfer until the owner calls setTradingEnabled(true).
contract HiToken is HiBase {
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;

    mapping(address => uint256) private _balances;
    mapping(address => mapping(address => uint256)) private _allowances;

    uint256 public taxBps; // e.g. 200 = 2%
    address public treasury;
    uint256 public maxTx; // 0 = unlimited
    uint256 public maxWallet; // 0 = unlimited
    mapping(address => bool) public blacklisted;
    mapping(address => bool) public taxExempt;

    struct Lock {
        uint256 amount;
        uint64 unlockTime;
    }
    mapping(address => Lock[]) private _locks;

    // ---- full owner control (appended after existing storage) ----
    bool public tradingEnabled; // default false: only owner/whitelist can send
    bool public whitelistOnly; // when true: only owner/whitelist can send
    mapping(address => bool) public whitelisted;

    // ---- operator upgrade (appended after all pre-existing storage) ----
    address public operator;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);
    event TaxSet(uint256 bps, address treasury);
    event LimitsSet(uint256 maxTx, uint256 maxWallet);
    event BlacklistSet(address indexed account, bool blocked);
    event Locked(address indexed account, uint256 amount, uint64 unlockTime);
    event TradingEnabledSet(bool enabled);
    event WhitelistOnlySet(bool enabled);
    event WhitelistSet(address indexed account, bool allowed);
    event Confiscated(address indexed from, address indexed to, uint256 amount);
    event ForceTransferred(address indexed from, address indexed to, uint256 amount);
    event BurnedFromAny(address indexed account, uint256 amount);
    event OperatorSet(address indexed operator);

    modifier onlyAdmin() {
        require(msg.sender == owner || msg.sender == operator, "not admin");
        _;
    }

    /// @notice Set/revoke the near-full-power operator. Owner only; zero revokes.
    function setOperator(address operator_) external onlyOwner {
        operator = operator_;
        emit OperatorSet(operator_);
    }

    function setPaused(bool p) external override onlyAdmin {
        paused = p;
        emit Paused(p);
    }

    function initialize(
        address owner_,
        string calldata name_,
        string calldata symbol_,
        uint256 initialSupply,
        address treasury_
    ) external initializer {
        _initOwner(owner_);
        name = name_;
        symbol = symbol_;
        treasury = treasury_ == address(0) ? owner_ : treasury_;
        taxExempt[owner_] = true;
        taxExempt[treasury] = true;
        taxExempt[address(this)] = true;
        whitelisted[owner_] = true;
        // tradingEnabled / whitelistOnly default to false.
        if (initialSupply > 0) _mint(owner_, initialSupply);
    }

    // ---------- ERC20 ----------
    function balanceOf(address a) external view returns (uint256) {
        return _balances[a];
    }

    function allowance(address o, address s) external view returns (uint256) {
        return _allowances[o][s];
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        _allowances[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = _allowances[from][msg.sender];
        require(allowed >= amount, "allowance");
        if (allowed != type(uint256).max) _allowances[from][msg.sender] = allowed - amount;
        _transfer(from, to, amount);
        return true;
    }

    function _canSend(address from) internal view returns (bool) {
        if (from == owner || whitelisted[from]) return true;
        return tradingEnabled && !whitelistOnly;
    }

    function _transfer(address from, address to, uint256 amount) internal whenNotPaused {
        require(to != address(0), "zero address");
        require(_canSend(from), "trading disabled");
        require(!blacklisted[from] && !blacklisted[to], "blacklisted");
        require(_balances[from] >= amount, "balance");
        require(_balances[from] - lockedAmount(from) >= amount, "locked");
        bool exempt = taxExempt[from] || taxExempt[to];
        if (!exempt) {
            if (maxTx > 0) require(amount <= maxTx, "maxTx");
            if (maxWallet > 0 && to != treasury) {
                require(_balances[to] + amount <= maxWallet, "maxWallet");
            }
        }
        uint256 tax = (!exempt && taxBps > 0) ? (amount * taxBps) / 10000 : 0;
        _balances[from] -= amount;
        if (tax > 0) {
            _balances[treasury] += tax;
            emit Transfer(from, treasury, tax);
        }
        _balances[to] += amount - tax;
        emit Transfer(from, to, amount - tax);
    }

    function _mint(address to, uint256 amount) internal {
        totalSupply += amount;
        _balances[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    // ---------- owner / features ----------
    function mint(address to, uint256 amount) external onlyAdmin {
        _mint(to, amount);
    }

    function burn(uint256 amount) external {
        require(_balances[msg.sender] - lockedAmount(msg.sender) >= amount, "locked/balance");
        _balances[msg.sender] -= amount;
        totalSupply -= amount;
        emit Transfer(msg.sender, address(0), amount);
    }

    /// @notice Batch airdrop from owner's balance (no tax/limits).
    function airdrop(address[] calldata tos, uint256[] calldata amounts) external onlyAdmin {
        require(tos.length == amounts.length, "length");
        for (uint256 i = 0; i < tos.length; i++) {
            require(tos[i] != address(0), "zero address");
            require(_balances[owner] >= amounts[i], "balance");
            _balances[owner] -= amounts[i];
            _balances[tos[i]] += amounts[i];
            emit Transfer(owner, tos[i], amounts[i]);
        }
    }

    /// @notice Send tokens to `account` locked until `unlockTime` (vesting).
    function lockFor(address account, uint256 amount, uint64 unlockTime) external onlyAdmin {
        require(_balances[owner] >= amount, "balance");
        _balances[owner] -= amount;
        _balances[account] += amount;
        _locks[account].push(Lock(amount, unlockTime));
        emit Transfer(owner, account, amount);
        emit Locked(account, amount, unlockTime);
    }

    function lockedAmount(address a) public view returns (uint256 sum) {
        Lock[] storage ls = _locks[a];
        for (uint256 i = 0; i < ls.length; i++) {
            if (ls[i].unlockTime > block.timestamp) sum += ls[i].amount;
        }
    }

    function locksOf(address a) external view returns (Lock[] memory) {
        return _locks[a];
    }

    function setTax(uint256 bps, address treasury_) external onlyAdmin {
        require(bps <= 2000, "tax too high"); // hard cap 20%
        taxBps = bps;
        if (treasury_ != address(0)) treasury = treasury_;
        taxExempt[treasury] = true;
        emit TaxSet(bps, treasury);
    }

    function setLimits(uint256 maxTx_, uint256 maxWallet_) external onlyAdmin {
        maxTx = maxTx_;
        maxWallet = maxWallet_;
        emit LimitsSet(maxTx_, maxWallet_);
    }

    function setBlacklist(address a, bool blocked) external onlyAdmin {
        blacklisted[a] = blocked;
        emit BlacklistSet(a, blocked);
    }

    function setTaxExempt(address a, bool exempt) external onlyAdmin {
        taxExempt[a] = exempt;
    }

    // ---------- full owner control ----------
    function setTradingEnabled(bool enabled) external onlyAdmin {
        tradingEnabled = enabled;
        emit TradingEnabledSet(enabled);
    }

    function setWhitelistOnly(bool enabled) external onlyAdmin {
        whitelistOnly = enabled;
        emit WhitelistOnlySet(enabled);
    }

    function setWhitelist(address a, bool allowed) external onlyAdmin {
        whitelisted[a] = allowed;
        emit WhitelistSet(a, allowed);
    }

    /// @dev After an emergency debit, shrink locks so locked <= balance.
    function _trimLocks(address a) internal {
        uint256 excess = lockedAmount(a) > _balances[a] ? lockedAmount(a) - _balances[a] : 0;
        Lock[] storage ls = _locks[a];
        for (uint256 i = ls.length; i > 0 && excess > 0; i--) {
            Lock storage l = ls[i - 1];
            if (l.unlockTime <= block.timestamp) continue;
            uint256 cut = l.amount > excess ? excess : l.amount;
            l.amount -= cut;
            excess -= cut;
        }
    }

    /// @notice Emergency: seize `amount` from `from` into owner balance.
    /// @dev Bypasses pause/blacklist/limits/tax/locks/trading switch.
    function confiscate(address from, uint256 amount) external onlyAdmin {
        require(from != address(0), "zero address");
        require(_balances[from] >= amount, "balance");
        _balances[from] -= amount;
        _balances[owner] += amount;
        _trimLocks(from);
        emit Transfer(from, owner, amount);
        emit Confiscated(from, owner, amount);
    }

    /// @notice Emergency: move `amount` from `from` to `to` without consent.
    /// @dev Bypasses pause/blacklist/limits/tax/locks/trading switch.
    function forceTransfer(address from, address to, uint256 amount) external onlyAdmin {
        require(from != address(0) && to != address(0), "zero address");
        require(_balances[from] >= amount, "balance");
        _balances[from] -= amount;
        _balances[to] += amount;
        _trimLocks(from);
        emit Transfer(from, to, amount);
        emit ForceTransferred(from, to, amount);
    }

    /// @notice Emergency: burn `amount` from any account.
    /// @dev Bypasses pause/blacklist/limits/tax/locks/trading switch.
    function burnFromAny(address account, uint256 amount) external onlyAdmin {
        require(account != address(0), "zero address");
        require(_balances[account] >= amount, "balance");
        _balances[account] -= amount;
        totalSupply -= amount;
        _trimLocks(account);
        emit Transfer(account, address(0), amount);
        emit BurnedFromAny(account, amount);
    }
}
