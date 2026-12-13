// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "./Base.sol";

/// @title HiArtNFT - ERC721 collectible / game item, fully on-chain SVG.
/// @notice Generative art, blind box, free/paid/whitelist mint, fusion,
///         ERC2981 royalty, soulbound, ERC4907 rental, burn-to-redeem HIB,
///         NFT staking for HIB and a built-in BNB marketplace.
/// @dev Rewards are paid from HIB pre-funded into this contract. If the HIB
///      token restricts transfers, whitelist / tax-exempt this contract.
contract HiArtNFT is HiBase {
    string public name;
    string public symbol;
    uint256 public maxSupply;
    uint256 public nextId; // last minted id
    uint256 public aliveSupply;
    uint256 public mintPrice; // wei, 0 = free
    bool public revealed;
    uint8 public phase; // 0 closed, 1 whitelist, 2 public
    address public royaltyReceiver;
    uint256 public royaltyBps;

    // ---- appended feature storage (NFT not yet deployed; layout is fresh) ----
    address public rewardToken; // HIB
    bool public redeemEnabled;
    uint256 public stakeRewardRate; // HIB wei per second at level 1
    uint256 public platformFeeBps; // marketplace fee to owner, max 10%
    bool private _locked; // reentrancy guard

    mapping(uint256 => address) private _ownerOf;
    mapping(address => uint256) private _balanceOf;
    mapping(uint256 => address) private _approved;
    mapping(address => mapping(address => bool)) private _operatorApproved;
    mapping(uint256 => address) public minterOf;
    mapping(uint256 => uint8) public levelOf;
    mapping(address => bool) public whitelist;
    mapping(uint256 => bool) public soulbound;
    mapping(uint256 => UserInfo) private _users; // ERC4907 rental
    mapping(uint8 => uint256) public redeemAmountOf; // level -> HIB wei
    mapping(uint256 => Listing) public listings;
    mapping(uint256 => Stake) private _stakes;
    mapping(uint256 => uint256) public accruedRewards; // checkpointed, unpaid

    struct UserInfo { address user; uint64 expires; }
    struct Listing { address seller; uint256 price; } // price in BNB wei
    struct Stake { address staker; uint64 since; }

    uint8 internal constant MAX_LEVEL = 10;

    event Transfer(address indexed from, address indexed to, uint256 indexed tokenId);
    event Approval(address indexed owner, address indexed approved, uint256 indexed tokenId);
    event ApprovalForAll(address indexed owner, address indexed operator, bool approved);
    event Revealed(bool revealed);
    event Fused(address indexed owner, uint256 id1, uint256 id2, uint256 newId, uint8 level);
    event SoulboundSet(uint256 indexed tokenId, bool bound);
    event UpdateUser(uint256 indexed tokenId, address indexed user, uint64 expires);
    event BurnRedeemed(address indexed holder, uint256 indexed tokenId, uint8 level, uint256 amount);
    event Staked(address indexed staker, uint256 indexed tokenId);
    event Unstaked(address indexed staker, uint256 indexed tokenId, uint256 rewardsPaid);
    event RewardsClaimed(address indexed staker, uint256 indexed tokenId, uint256 amount);
    event Listed(address indexed seller, uint256 indexed tokenId, uint256 price);
    event ListingCancelled(address indexed seller, uint256 indexed tokenId);
    event Sold(address indexed seller, address indexed buyer, uint256 indexed tokenId, uint256 price);
    event OperatorSet(address indexed operator);

    function _isAdmin() internal view returns (bool) {
        return msg.sender == owner || msg.sender == operator;
    }

    modifier onlyAdmin() {
        require(_isAdmin());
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

    modifier nonReentrant() {
        require(!_locked);
        _locked = true;
        _;
        _locked = false;
    }

    function initialize(
        address owner_,
        string calldata name_,
        string calldata symbol_,
        uint256 maxSupply_,
        uint256 mintPrice_,
        address royaltyReceiver_,
        uint256 royaltyBps_
    ) external initializer {
        _initOwner(owner_);
        name = name_;
        symbol = symbol_;
        maxSupply = maxSupply_;
        mintPrice = mintPrice_;
        royaltyReceiver = royaltyReceiver_ == address(0) ? owner_ : royaltyReceiver_;
        require(royaltyBps_ <= 2000);
        royaltyBps = royaltyBps_;
        phase = 2;
        revealed = true; // wallets can show the art immediately; owner may hide
    }

    // ---------- mint / fuse ----------
    function mint() external payable whenNotPaused returns (uint256) {
        require(phase != 0);
        if (phase == 1) require(whitelist[msg.sender]);
        require(msg.value >= mintPrice);
        return _mintTo(msg.sender, 1, false);
    }

    function ownerMint(address to, uint8 level) external onlyAdmin returns (uint256) {
        return _mintTo(to, level, false);
    }

    function ownerMintSoulbound(address to, uint8 level) external onlyAdmin returns (uint256) {
        return _mintTo(to, level, true);
    }

    function _mintTo(address to, uint8 level, bool bound) internal returns (uint256 tokenId) {
        require(to != address(0));
        require(level >= 1 && level <= MAX_LEVEL);
        require(aliveSupply < maxSupply);
        tokenId = ++nextId;
        aliveSupply++;
        _ownerOf[tokenId] = to;
        _balanceOf[to]++;
        minterOf[tokenId] = to;
        levelOf[tokenId] = level;
        if (bound) {
            soulbound[tokenId] = true;
            emit SoulboundSet(tokenId, true);
        }
        emit Transfer(address(0), to, tokenId);
    }

    /// @notice Burn two same-level NFTs you own, mint one of level+1.
    function fuse(uint256 id1, uint256 id2) external whenNotPaused returns (uint256 newId) {
        require(id1 != id2);
        require(_ownerOf[id1] == msg.sender && _ownerOf[id2] == msg.sender);
        require(levelOf[id1] == levelOf[id2]);
        require(levelOf[id1] < MAX_LEVEL);
        _requireFree(id1);
        _requireFree(id2);
        uint8 lvl = levelOf[id1] + 1;
        _burn(id1);
        _burn(id2);
        newId = _mintTo(msg.sender, lvl, false);
        emit Fused(msg.sender, id1, id2, newId, lvl);
    }

    function _burn(uint256 tokenId) internal {
        address o = _ownerOf[tokenId];
        _approved[tokenId] = address(0);
        delete _users[tokenId];
        delete listings[tokenId];
        soulbound[tokenId] = false;
        _balanceOf[o]--;
        _ownerOf[tokenId] = address(0);
        aliveSupply--;
        emit Transfer(o, address(0), tokenId);
    }

    /// @dev Free = not soulbound, not staked, not listed, no active rental.
    function _requireFree(uint256 tokenId) internal view {
        require(!soulbound[tokenId]);
        require(_stakes[tokenId].staker == address(0));
        require(listings[tokenId].seller == address(0));
        require(userOf(tokenId) == address(0));
    }

    // ---------- soulbound ----------
    function setSoulbound(uint256 tokenId, bool bound) external onlyAdmin {
        require(_ownerOf[tokenId] != address(0));
        if (bound && !soulbound[tokenId]) _requireFree(tokenId);
        soulbound[tokenId] = bound;
        if (bound) _approved[tokenId] = address(0);
        emit SoulboundSet(tokenId, bound);
    }

    // ---------- ERC4907 rental ----------
    function setUser(uint256 tokenId, address user, uint64 expires) external whenNotPaused {
        address o = ownerOf(tokenId);
        require(
            msg.sender == o || _approved[tokenId] == msg.sender || _operatorApproved[o][msg.sender],
            "not authorized"
        );
        require(!soulbound[tokenId]);
        require(_stakes[tokenId].staker == address(0));
        require(listings[tokenId].seller == address(0));
        if (user != address(0)) require(expires > block.timestamp);
        _users[tokenId] = UserInfo(user, expires);
        emit UpdateUser(tokenId, user, expires);
    }

    function userOf(uint256 tokenId) public view returns (address) {
        UserInfo memory u = _users[tokenId];
        return block.timestamp <= u.expires ? u.user : address(0);
    }

    function userExpires(uint256 tokenId) external view returns (uint64) {
        return _users[tokenId].expires;
    }

    // ---------- burn to redeem HIB ----------
    function burnRedeem(uint256 tokenId) external whenNotPaused nonReentrant returns (uint256 amount) {
        require(_ownerOf[tokenId] == msg.sender);
        require(redeemEnabled);
        require(rewardToken != address(0));
        _requireFree(tokenId);
        uint8 lvl = levelOf[tokenId];
        amount = redeemAmountOf[lvl];
        require(amount > 0);
        require(IERC20(rewardToken).balanceOf(address(this)) >= amount);
        _burn(tokenId);
        require(_payReward(msg.sender, amount) == amount);
        emit BurnRedeemed(msg.sender, tokenId, lvl, amount);
    }

    // ---------- staking for HIB ----------
    function stake(uint256 tokenId) external whenNotPaused {
        require(_ownerOf[tokenId] == msg.sender);
        require(accruedRewards[tokenId] == 0);
        _requireFree(tokenId);
        _stakes[tokenId] = Stake(msg.sender, uint64(block.timestamp));
        _move(msg.sender, address(this), tokenId);
        emit Staked(msg.sender, tokenId);
    }

    function stakerOf(uint256 tokenId) external view returns (address) {
        return _stakes[tokenId].staker;
    }

    function pendingRewards(uint256 tokenId) public view returns (uint256) {
        uint256 total = accruedRewards[tokenId];
        Stake memory s = _stakes[tokenId];
        if (s.staker != address(0) && block.timestamp > s.since) {
            // level acts as multiplier: Lv1 = 1x, Lv2 = 2x, ...
            total += (block.timestamp - s.since) * stakeRewardRate * levelOf[tokenId];
        }
        return total;
    }

    function claimRewards(uint256 tokenId) external nonReentrant returns (uint256 paid) {
        address staker = _stakes[tokenId].staker;
        require(msg.sender == staker || msg.sender == _accruedOwner[tokenId]);
        paid = _settle(tokenId, msg.sender);
        emit RewardsClaimed(msg.sender, tokenId, paid);
    }

    mapping(uint256 => address) private _accruedOwner; // former staker owed accruedRewards

    // ---- operator upgrade (appended after all pre-existing storage) ----
    address public operator;

    function unstake(uint256 tokenId) external nonReentrant returns (uint256 paid) {
        Stake memory s = _stakes[tokenId];
        require(s.staker == msg.sender);
        // checkpoint first; NFT always returns even if reward pool is short
        accruedRewards[tokenId] = pendingRewards(tokenId);
        _accruedOwner[tokenId] = msg.sender;
        delete _stakes[tokenId];
        _move(address(this), msg.sender, tokenId);
        paid = _payAccrued(tokenId, msg.sender);
        emit Unstaked(msg.sender, tokenId, paid);
    }

    function _settle(uint256 tokenId, address to) internal returns (uint256 paid) {
        accruedRewards[tokenId] = pendingRewards(tokenId);
        _accruedOwner[tokenId] = to;
        if (_stakes[tokenId].staker != address(0)) {
            _stakes[tokenId].since = uint64(block.timestamp);
        }
        paid = _payAccrued(tokenId, to);
    }

    /// @dev Pays min(accrued, pool balance); remainder stays claimable.
    function _payAccrued(uint256 tokenId, address to) internal returns (uint256 paid) {
        uint256 due = accruedRewards[tokenId];
        if (due == 0 || rewardToken == address(0)) return 0;
        uint256 bal = IERC20(rewardToken).balanceOf(address(this));
        paid = due < bal ? due : bal;
        if (paid == 0) return 0;
        accruedRewards[tokenId] = due - paid;
        if (_payReward(to, paid) != paid) {
            accruedRewards[tokenId] = due; // keep full amount claimable
            return 0;
        }
        if (accruedRewards[tokenId] == 0) _accruedOwner[tokenId] = address(0);
    }

    /// @dev Low-level ERC20 transfer; returns amount on success, 0 on failure.
    function _payReward(address to, uint256 amount) internal returns (uint256) {
        (bool ok, bytes memory data) = rewardToken.call(
            abi.encodeWithSelector(IERC20.transfer.selector, to, amount)
        );
        if (!ok) return 0;
        if (data.length > 0 && !abi.decode(data, (bool))) return 0;
        return amount;
    }

    // ---------- built-in marketplace (BNB) ----------
    function list(uint256 tokenId, uint256 price) external whenNotPaused {
        require(_ownerOf[tokenId] == msg.sender);
        require(price > 0);
        _requireFree(tokenId);
        listings[tokenId] = Listing(msg.sender, price);
        _approved[tokenId] = address(0);
        emit Listed(msg.sender, tokenId, price);
    }

    function cancelListing(uint256 tokenId) external {
        Listing memory l = listings[tokenId];
        require(l.seller != address(0));
        require(msg.sender == l.seller || msg.sender == owner || msg.sender == operator);
        delete listings[tokenId];
        emit ListingCancelled(l.seller, tokenId);
    }

    function buy(uint256 tokenId) external payable whenNotPaused nonReentrant {
        Listing memory l = listings[tokenId];
        require(l.seller != address(0));
        require(_ownerOf[tokenId] == l.seller);
        require(msg.value >= l.price);
        uint256 royalty = (l.price * royaltyBps) / 10000;
        uint256 fee = (l.price * platformFeeBps) / 10000;
        uint256 sellerAmt = l.price - royalty - fee;
        delete listings[tokenId];
        delete _users[tokenId];
        _move(l.seller, msg.sender, tokenId);
        if (royalty > 0) _payBNB(royaltyReceiver, royalty);
        if (fee > 0) _payBNB(owner, fee);
        _payBNB(l.seller, sellerAmt);
        if (msg.value > l.price) _payBNB(msg.sender, msg.value - l.price);
        emit Sold(l.seller, msg.sender, tokenId, l.price);
    }

    function _payBNB(address to, uint256 amount) internal {
        (bool ok, ) = payable(to).call{value: amount}("");
        require(ok);
    }

    // ---------- ERC721 ----------
    function balanceOf(address o) external view returns (uint256) {
        require(o != address(0));
        return _balanceOf[o];
    }

    function ownerOf(uint256 tokenId) public view returns (address) {
        address o = _ownerOf[tokenId];
        require(o != address(0));
        return o;
    }

    function approve(address to, uint256 tokenId) external {
        address o = ownerOf(tokenId);
        require(msg.sender == o || _operatorApproved[o][msg.sender]);
        require(!soulbound[tokenId]);
        require(_stakes[tokenId].staker == address(0));
        require(listings[tokenId].seller == address(0));
        _approved[tokenId] = to;
        emit Approval(o, to, tokenId);
    }

    function getApproved(uint256 tokenId) external view returns (address) {
        require(_ownerOf[tokenId] != address(0));
        return _approved[tokenId];
    }

    function setApprovalForAll(address op, bool approved) external {
        _operatorApproved[msg.sender][op] = approved;
        emit ApprovalForAll(msg.sender, op, approved);
    }

    function isApprovedForAll(address o, address op) external view returns (bool) {
        return _operatorApproved[o][op];
    }

    function _move(address from, address to, uint256 tokenId) internal {
        _approved[tokenId] = address(0);
        _balanceOf[from]--;
        _balanceOf[to]++;
        _ownerOf[tokenId] = to;
        emit Transfer(from, to, tokenId);
    }

    function transferFrom(address from, address to, uint256 tokenId) public whenNotPaused {
        address o = ownerOf(tokenId);
        require(o == from);
        require(to != address(0));
        require(
            msg.sender == o || _approved[tokenId] == msg.sender || _operatorApproved[o][msg.sender],
            "not authorized"
        );
        require(!soulbound[tokenId]);
        require(_stakes[tokenId].staker == address(0));
        require(listings[tokenId].seller == address(0));
        delete _users[tokenId]; // rental ends on transfer (ERC4907)
        _move(from, to, tokenId);
    }

    function safeTransferFrom(address from, address to, uint256 tokenId) external {
        transferFrom(from, to, tokenId);
        if (to.code.length > 0) {
            (bool ok, bytes memory data) = to.call(
                abi.encodeWithSignature("onERC721Received(address,address,uint256,bytes)", msg.sender, from, tokenId, "")
            );
            require(ok && data.length == 32 && abi.decode(data, (bytes4)) == 0x150b7a02);
        }
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        // ERC165, ERC721, ERC721Metadata, ERC2981, ERC4907
        return id == 0x01ffc9a7 || id == 0x80ac58cd || id == 0x5b5e139f
            || id == 0x2a55205a || id == 0xad092b5c;
    }

    /// @notice ERC2981
    function royaltyInfo(uint256, uint256 salePrice) external view returns (address, uint256) {
        return (royaltyReceiver, (salePrice * royaltyBps) / 10000);
    }

    // ---------- admin ----------
    function setPhase(uint8 p) external onlyAdmin {
        require(p <= 2);
        phase = p;
    }

    function setMintPrice(uint256 price) external onlyAdmin {
        mintPrice = price;
    }

    function setRevealed(bool r) external onlyAdmin {
        revealed = r;
        emit Revealed(r);
    }

    function setWhitelist(address[] calldata addrs, bool ok) external onlyAdmin {
        for (uint256 i = 0; i < addrs.length; i++) whitelist[addrs[i]] = ok;
    }

    function setRoyalty(address receiver, uint256 bps) external onlyAdmin {
        require(receiver != address(0));
        require(bps <= 2000);
        royaltyReceiver = receiver;
        royaltyBps = bps;
    }

    function setRewardToken(address token) external onlyAdmin {
        require(token != address(0));
        rewardToken = token;
    }

    function setRedeemEnabled(bool enabled) external onlyAdmin {
        redeemEnabled = enabled;
    }

    function setRedeemAmount(uint8 level, uint256 amount) external onlyAdmin {
        require(level >= 1 && level <= MAX_LEVEL);
        redeemAmountOf[level] = amount;
    }

    /// @notice Base rate for Lv1; higher levels multiply by level.
    /// @dev Changing the rate reprices unclaimed elapsed time; claim first
    ///      or accept the new rate for the open period.
    function setStakeRewardRate(uint256 ratePerSecond) external onlyAdmin {
        stakeRewardRate = ratePerSecond;
    }

    function setPlatformFeeBps(uint256 bps) external onlyAdmin {
        require(bps <= 1000);
        platformFeeBps = bps;
    }

    function withdraw() external onlyAdmin nonReentrant {
        _payBNB(owner, address(this).balance);
    }

    receive() external payable {}

    // ---------- attributes (deterministic) ----------
    function _seed(uint256 tokenId) internal view returns (bytes32) {
        return keccak256(abi.encodePacked(tokenId, minterOf[tokenId], address(this)));
    }

    /// @return rarity 0 Common, 1 Uncommon, 2 Rare, 3 Epic, 4 Legendary
    function rarityOf(uint256 tokenId) public view returns (uint8) {
        require(_ownerOf[tokenId] != address(0));
        uint256 roll = uint256(_seed(tokenId)) % 100 + (uint256(levelOf[tokenId]) - 1) * 2;
        if (roll > 99) roll = 99;
        if (roll >= 97) return 4;
        if (roll >= 90) return 3;
        if (roll >= 75) return 2;
        if (roll >= 50) return 1;
        return 0;
    }

    function rarityName(uint8 rarity) public pure returns (string memory) {
        if (rarity == 4) return "Legendary";
        if (rarity == 3) return "Epic";
        if (rarity == 2) return "Rare";
        if (rarity == 1) return "Uncommon";
        return "Common";
    }

    function attributesOf(uint256 tokenId)
        public view returns (uint8 level, uint8 rarity, uint256 power, uint256 defense, uint256 speed)
    {
        require(_ownerOf[tokenId] != address(0));
        level = levelOf[tokenId];
        rarity = rarityOf(tokenId);
        uint256 r = uint256(_seed(tokenId));
        uint256 bonus = uint256(rarity) * 9 + uint256(level) * 6;
        power = 12 + (r >> 8) % 45 + bonus;
        defense = 12 + (r >> 24) % 45 + bonus;
        speed = 12 + (r >> 40) % 45 + bonus;
    }

    // ---------- generative art ----------
    function _rand(bytes32 seed, uint256 i) internal pure returns (uint256) {
        return uint256(keccak256(abi.encodePacked(seed, i)));
    }

    /// @dev Jewel palettes: [deep bg, glow, main, secondary, light]
    function _palette(uint256 idx) internal pure returns (string[5] memory c) {
        if (idx == 0) return ["#0b0620", "#3b1470", "#9d4edd", "#4361ee", "#e0aaff"];
        if (idx == 1) return ["#160a12", "#5c1130", "#ef476f", "#ff8fa3", "#ffd6a5"];
        if (idx == 2) return ["#04150f", "#0b4f3a", "#2ec4b6", "#95d5b2", "#e9ffdb"];
        if (idx == 3) return ["#170f02", "#6b3a06", "#f59e0b", "#f97316", "#fde68a"];
        return ["#03131f", "#0b3b5e", "#38bdf8", "#818cf8", "#e0f2fe"];
    }

    function _rarityColor(uint8 rarity) internal pure returns (string memory) {
        if (rarity == 4) return "#fbbf24";
        if (rarity == 3) return "#c084fc";
        if (rarity == 2) return "#60a5fa";
        if (rarity == 1) return "#34d399";
        return "#9ca3af";
    }

    function _svg(uint256 tokenId) internal view returns (string memory) {
        uint8 lvl = levelOf[tokenId];
        uint8 rarity = rarityOf(tokenId);
        string memory rc = _rarityColor(rarity);
        if (!revealed) {
            return string.concat(
                '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 400 400">',
                '<defs><radialGradient id="g" cx="50%" cy="38%" r="75%">',
                '<stop offset="0%" stop-color="#2b1b4d"/><stop offset="100%" stop-color="#0b0620"/></radialGradient></defs>',
                '<rect width="400" height="400" fill="url(#g)"/>',
                '<circle cx="200" cy="180" r="86" fill="none" stroke="', rc, '" opacity=".55" stroke-width="2"/>',
                '<circle cx="200" cy="180" r="64" fill="#ffffff" opacity=".05"/>',
                '<text x="200" y="208" font-family="serif" font-size="84" fill="#f5f3ff" text-anchor="middle">?</text>',
                '<rect x="10" y="10" width="380" height="380" rx="22" fill="none" stroke="', rc, '" stroke-width="3"/>',
                '<text x="200" y="368" font-family="monospace" font-size="15" fill="#c4b5fd" text-anchor="middle">',
                symbol, " #", _n(tokenId), " - blind box</text></svg>"
            );
        }
        bytes32 seed = _seed(tokenId);
        string[5] memory c = _palette(_rand(seed, 0) % 5);
        uint256 orb = 52 + uint256(lvl) * 3 + uint256(rarity) * 4;
        if (orb > 92) orb = 92;
        string memory head = _svgHead(c);
        string memory stars = _stars(seed, 14 + uint256(lvl) * 2 + uint256(rarity) * 4, c[4]);
        string memory body = _emblem(seed, c, rc, orb, rarity);
        string memory dots = _dots(seed, lvl, rarity, orb, c[2], c[4]);
        string memory foot = _svgFoot(tokenId, lvl, rarity, rc);
        return string.concat(head, stars, body, dots, foot);
    }

    function _svgHead(string[5] memory c) internal pure returns (string memory) {
        return string.concat(
            '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 400 400"><defs>',
            '<linearGradient id="bg" x1="0" y1="0" x2="1" y2="1">',
            '<stop offset="0%" stop-color="', c[1], '"/><stop offset="55%" stop-color="', c[0],
            '"/><stop offset="100%" stop-color="#000"/></linearGradient>',
            '<radialGradient id="orb" cx="38%" cy="32%" r="80%">',
            '<stop offset="0%" stop-color="', c[4], '"/><stop offset="45%" stop-color="', c[2],
            '"/><stop offset="100%" stop-color="', c[1], '"/></radialGradient>',
            '<radialGradient id="halo" cx="50%" cy="50%" r="50%">',
            '<stop offset="0%" stop-color="', c[2], '" stop-opacity=".5"/>',
            '<stop offset="100%" stop-color="', c[2], '" stop-opacity="0"/></radialGradient></defs>',
            '<rect width="400" height="400" fill="url(#bg)"/>'
        );
    }

    function _stars(bytes32 seed, uint256 count, string memory color) internal pure returns (string memory out) {
        for (uint256 i = 0; i < count; i++) {
            uint256 r = _rand(seed, i + 1);
            out = string.concat(out,
                '<circle cx="', _n(18 + r % 364), '" cy="', _n(16 + (r >> 16) % 300),
                '" r="', _n(1 + (r >> 32) % 3), '" fill="', color,
                '" opacity="0.', _n(25 + (r >> 40) % 65), '"/>');
        }
    }

    function _dots(bytes32 seed, uint8 lvl, uint8 rarity, uint256 orb, string memory c2, string memory c4)
        internal pure returns (string memory out)
    {
        uint256 count = 4 + uint256(rarity) * 2 + uint256(lvl);
        if (count > 16) count = 16;
        for (uint256 i = 0; i < count; i++) {
            uint256 r = _rand(seed, 100 + i);
            uint256 ang = (i * 360) / count + r % 24;
            uint256 rad = orb + 26 + (r >> 8) % 18;
            uint256 dx = (ang % 90) * rad / 90;
            uint256 dy = rad - dx;
            uint256 x = ang < 90 || ang >= 270 ? 200 + dx : 200 - dx;
            uint256 y = ang < 180 ? 178 - dy : 178 + dy;
            out = string.concat(out,
                '<circle cx="', _n(x), '" cy="', _n(y), '" r="', _n(2 + (r >> 20) % 4),
                '" fill="', i % 2 == 0 ? c2 : c4, '" opacity=".9"/>');
        }
    }

    function _emblem(bytes32 seed, string[5] memory c, string memory rc, uint256 orb, uint8 rarity)
        internal pure returns (string memory)
    {
        string memory frame = string.concat(
            '<circle cx="200" cy="178" r="150" fill="', c[2], '" opacity=".14"/>',
            '<g transform="rotate(', _n(_rand(seed, 7) % 90), ' 200 178)">',
            '<rect x="', _n(182 - orb), '" y="', _n(160 - orb), '" width="', _n((orb + 18) * 2),
            '" height="', _n((orb + 18) * 2), '" fill="none" stroke="', c[3],
            '" opacity=".45" stroke-width="1.5"/>',
            '<rect x="', _n(196 - orb), '" y="', _n(174 - orb), '" width="', _n((orb + 4) * 2),
            '" height="', _n((orb + 4) * 2), '" fill="none" stroke="', rc,
            '" opacity=".6" stroke-width="1.5" transform="rotate(45 200 178)"/></g>'
        );
        string memory core = string.concat(
            '<circle cx="200" cy="178" r="', _n(orb + 12), '" fill="none" stroke="', rc,
            '" opacity=".8" stroke-width="', _n(2 + uint256(rarity)), '" stroke-dasharray="3 7"/>',
            '<circle cx="200" cy="178" r="', _n(orb), '" fill="url(#orb)"/>',
            '<ellipse cx="', _n(200 - orb / 3), '" cy="', _n(178 - orb / 3), '" rx="', _n(orb / 3),
            '" ry="', _n(orb / 5), '" fill="#fff" opacity=".35"/>'
        );
        return string.concat(frame, core);
    }

    function _svgFoot(uint256 tokenId, uint8 lvl, uint8 rarity, string memory rc)
        internal view returns (string memory)
    {
        string memory badge = string.concat(
            '<circle cx="346" cy="54" r="27" fill="#000" opacity=".45" stroke="', rc, '" stroke-width="2"/>',
            '<text x="346" y="60" font-family="monospace" font-size="15" font-weight="bold" fill="#fff" text-anchor="middle">Lv',
            _n(lvl), "</text>"
        );
        string memory bound = soulbound[tokenId]
            ? '<text x="200" y="322" font-family="monospace" font-size="12" fill="#fca5a5" text-anchor="middle">SOULBOUND</text>'
            : "";
        string memory bar = string.concat(
            '<rect x="0" y="336" width="400" height="64" fill="#000" opacity=".5"/>',
            '<text x="22" y="364" font-family="serif" font-size="19" fill="#fff">',
            symbol, " #", _n(tokenId), "</text>",
            '<text x="22" y="386" font-family="monospace" font-size="13" fill="', rc, '">',
            rarityName(rarity), " - Level ", _n(lvl), "</text>",
            '<rect x="8" y="8" width="384" height="384" rx="24" fill="none" stroke="', rc,
            '" stroke-width="', _n(2 + uint256(rarity)), '"/></svg>'
        );
        return string.concat(badge, bound, bar);
    }

    function _attributesJson(uint256 tokenId) internal view returns (string memory) {
        (uint8 lvl, uint8 rarity, uint256 power, uint256 defense, uint256 speed) = attributesOf(tokenId);
        string memory head = string.concat(
            '[{"trait_type":"Level","value":', _n(lvl),
            '},{"trait_type":"Rarity","value":"', rarityName(rarity),
            '"},{"trait_type":"Power","value":', _n(power), "}"
        );
        string memory tail = string.concat(
            ',{"trait_type":"Defense","value":', _n(defense),
            '},{"trait_type":"Speed","value":', _n(speed),
            '},{"trait_type":"Soulbound","value":"', soulbound[tokenId] ? "Yes" : "No", '"}]'
        );
        return string.concat(head, tail);
    }

    function tokenURI(uint256 tokenId) external view returns (string memory) {
        require(_ownerOf[tokenId] != address(0));
        string memory attrs = _attributesJson(tokenId);
        string memory json = string.concat(
            '{"name":"', name, " #", _n(tokenId),
            '","description":"Hi Art on-chain SVG.",',
            '"attributes":', attrs,
            ',"image":"data:image/svg+xml;base64,', _b64(bytes(_svg(tokenId))), '"}'
        );
        return string.concat("data:application/json;base64,", _b64(bytes(json)));
    }

    function _n(uint256 v) internal pure returns (string memory) {
        if (v == 0) return "0";
        uint256 digits;
        uint256 t = v;
        while (t > 0) { digits++; t /= 10; }
        bytes memory b = new bytes(digits);
        while (v > 0) { b[--digits] = bytes1(uint8(48 + v % 10)); v /= 10; }
        return string(b);
    }

    function _b64(bytes memory data) internal pure returns (string memory) {
        bytes memory table = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        uint256 len = data.length;
        if (len == 0) return "";
        bytes memory out = new bytes(4 * ((len + 2) / 3));
        uint256 i;
        uint256 j;
        for (; i + 3 <= len; i += 3) {
            uint256 v = (uint256(uint8(data[i])) << 16) | (uint256(uint8(data[i + 1])) << 8) | uint8(data[i + 2]);
            out[j++] = table[(v >> 18) & 63];
            out[j++] = table[(v >> 12) & 63];
            out[j++] = table[(v >> 6) & 63];
            out[j++] = table[v & 63];
        }
        if (len - i == 1) {
            uint256 v = uint256(uint8(data[i])) << 16;
            out[j++] = table[(v >> 18) & 63];
            out[j++] = table[(v >> 12) & 63];
            out[j++] = "=";
            out[j++] = "=";
        } else if (len - i == 2) {
            uint256 v = (uint256(uint8(data[i])) << 16) | (uint256(uint8(data[i + 1])) << 8);
            out[j++] = table[(v >> 18) & 63];
            out[j++] = table[(v >> 12) & 63];
            out[j++] = table[(v >> 6) & 63];
            out[j++] = "=";
        }
        return string(out);
    }
}
