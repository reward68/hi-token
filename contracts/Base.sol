// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @notice Shared base: initializer, owner, pause, UUPS upgrade authorization.
/// @dev Self-contained (no OpenZeppelin). Storage layout: these variables are
///      always first in every implementation. NEVER reorder/remove variables
///      in an upgrade; only append new ones at the end of each contract.
abstract contract HiBase {
    bool private _initialized;
    address public owner;
    bool public paused;

    event OwnershipTransferred(address indexed prev, address indexed next);
    event Paused(bool paused);
    event Upgraded(address indexed newImplementation);

    bytes32 internal constant IMPL_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc; // ERC1967

    modifier onlyOwner() {
        require(msg.sender == owner, "not owner");
        _;
    }

    modifier whenNotPaused() {
        require(!paused, "paused");
        _;
    }

    modifier initializer() {
        require(!_initialized, "already initialized");
        _initialized = true;
        _;
    }

    function _initOwner(address owner_) internal {
        require(owner_ != address(0), "zero owner");
        owner = owner_;
        emit OwnershipTransferred(address(0), owner_);
    }

    function transferOwnership(address next) external onlyOwner {
        require(next != address(0), "zero address");
        emit OwnershipTransferred(owner, next);
        owner = next;
    }

    function setPaused(bool p) external virtual onlyOwner {
        paused = p;
        emit Paused(p);
    }

    /// @notice UUPS: upgrade logic, keep proxy address/state.
    function upgradeToAndCall(address newImpl, bytes calldata data) external payable onlyOwner {
        require(newImpl.code.length > 0, "not contract");
        // sanity: new implementation must report the ERC1967 slot (UUPS check)
        try IProxiable(newImpl).proxiableUUID() returns (bytes32 slot) {
            require(slot == IMPL_SLOT, "not UUPS");
        } catch {
            revert("not UUPS");
        }
        assembly {
            sstore(IMPL_SLOT, newImpl)
        }
        emit Upgraded(newImpl);
        if (data.length > 0) {
            (bool ok, bytes memory ret) = newImpl.delegatecall(data);
            if (!ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
    }

    function proxiableUUID() external pure returns (bytes32) {
        return IMPL_SLOT;
    }
}

interface IProxiable {
    function proxiableUUID() external view returns (bytes32);
}

/// @notice Minimal ERC1967 proxy. Deploy implementation first, then this proxy
///         with initialize(...) calldata; users always talk to the proxy.
contract HiProxy {
    bytes32 internal constant IMPL_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    constructor(address impl, bytes memory initData) payable {
        require(impl.code.length > 0, "not contract");
        assembly {
            sstore(IMPL_SLOT, impl)
        }
        if (initData.length > 0) {
            (bool ok, bytes memory ret) = impl.delegatecall(initData);
            if (!ok) {
                assembly {
                    revert(add(ret, 32), mload(ret))
                }
            }
        }
    }

    function implementation() external view returns (address impl) {
        assembly {
            impl := sload(IMPL_SLOT)
        }
    }

    fallback() external payable {
        address impl;
        assembly {
            impl := sload(IMPL_SLOT)
        }
        assembly {
            calldatacopy(0, 0, calldatasize())
            let ok := delegatecall(gas(), impl, 0, calldatasize(), 0, 0)
            returndatacopy(0, 0, returndatasize())
            switch ok
            case 0 { revert(0, returndatasize()) }
            default { return(0, returndatasize()) }
        }
    }

    receive() external payable {}
}

interface IERC20 {
    function totalSupply() external view returns (uint256);
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
    function approve(address, uint256) external returns (bool);
    function allowance(address, address) external view returns (uint256);
}

interface IERC721 {
    function balanceOf(address) external view returns (uint256);
    function ownerOf(uint256) external view returns (address);
    function transferFrom(address, address, uint256) external;
    function safeTransferFrom(address, address, uint256) external;
    function royaltyInfo(uint256, uint256) external view returns (address, uint256);
}
