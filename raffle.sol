// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/Strings.sol"; // For tokenURI conversion
import "@chainlink/contracts/src/v0.8/VRFConsumerBaseV2.sol"; // Chainlink VRF Consumer Base Contract
import "@chainlink/contracts/src/v0.8/interfaces/VRFCoordinatorV2Interface.sol"; // Chainlink VRF Coordinator Interface

contract GenerativeRaffleNFT is ERC721, Ownable, ReentrancyGuard, VRFConsumerBaseV2 {
    using Strings for uint256;

    // --- Raffle State Variables ---
    uint256 public totalPot; // Accumulates all ETH from ticket sales
    uint256 public nextTokenId; // Counter for the next NFT ID to mint (also total tickets minted)
    bool public raffleEnded; // Flag to stop minting after the draw is initiated
    uint256 public ticketPrice; // The price (in ETH) for one raffle ticket

    // --- Generative Image Configuration ---
    string private _baseTokenURI; // Base URI for metadata where generative image details will reside

    // --- Chainlink VRF Variables ---
    VRFCoordinatorV2Interface public immutable i_vrfCoordinator; // Chainlink VRF Coordinator address
    uint64 public immutable i_subscriptionId; // Your Chainlink VRF Subscription ID
    bytes32 public immutable i_keyHash; // Key Hash for the desired randomness (e.g., Ethereum Mainnet: 0x474e34a077df58807dbe9c96d3c009b23add5fcd728bb766d320015ce282a335)
    uint16 public immutable i_requestConfirmations; // How many blocks to wait for VRF result
    uint32 public immutable i_callbackGasLimit; // Gas limit for the fulfillRandomWords callback
    uint32 public constant NUM_RANDOM_WORDS = 1; // We only need 1 random number for this raffle

    uint256 public s_lastRequestId; // Stores the last request ID from Chainlink VRF
    uint256 public s_winningTicketId; // Stores the determined winning token ID

    // --- Events ---
    event NFTMinted(address indexed minter, uint256 tokenId, uint256 ticketPrice);
    event RandomnessRequested(uint256 indexed requestId, uint256 numTickets);
    event WinnerAnnounced(uint256 indexed winningTokenId, address indexed winnerAddress, uint256 prizeAmount);
    event FeeWithdrawn(address indexed recipient, uint256 amount);

    /**
     * @dev Constructor for the GenerativeRaffleNFT contract.
     * @param name_ The name of the NFT collection.
     * @param symbol_ The symbol of the NFT collection.
     * @param baseTokenURI_ The base URI for the NFT metadata (e.g., "ipfs://YOUR_CID/").
     * @param vrfCoordinator_ The address of the Chainlink VRF Coordinator contract.
     * @param subscriptionId_ Your Chainlink VRF subscription ID (fund this on vrf.chain.link).
     * @param keyHash_ The key hash for the randomness source.
     * @param requestConfirmations_ The number of block confirmations to wait for the VRF result.
     * @param callbackGasLimit_ The maximum gas for the fulfillRandomWords callback.
     * @param initialTicketPrice_ The initial price for each raffle ticket.
     */
    constructor(
        string memory name_,
        string memory symbol_,
        string memory baseTokenURI_,
        address vrfCoordinator_,
        uint64 subscriptionId_,
        bytes32 keyHash_,
        uint16 requestConfirmations_,
        uint32 callbackGasLimit_,
        uint256 initialTicketPrice_
    )
        ERC721(name_, symbol_)
        Ownable(msg.sender) // Sets the contract deployer as the owner
        VRFConsumerBaseV2(vrfCoordinator_) // Initializes VRFConsumerBaseV2
    {
        i_vrfCoordinator = VRFCoordinatorV2Interface(vrfCoordinator_);
        i_subscriptionId = subscriptionId_;
        i_keyHash = keyHash_;
        i_requestConfirmations = requestConfirmations_;
        i_callbackGasLimit = callbackGasLimit_;

        _baseTokenURI = baseTokenURI_;
        ticketPrice = initialTicketPrice_;
        nextTokenId = 0;
        raffleEnded = false;
        totalPot = 0;
    }

    /**
     * @dev Sets the ticket price. Only callable by the owner before the raffle ends.
     * @param _newTicketPrice The new price for each raffle ticket.
     */
    function setTicketPrice(uint256 _newTicketPrice) public onlyOwner {
        require(!raffleEnded, "Cannot change ticket price after raffle has ended.");
        ticketPrice = _newTicketPrice;
    }

    /**
     * @dev Allows users to mint a raffle NFT by sending the exact ticket price in ETH.
     * The NFT ID represents their raffle ticket.
     */
    function mint() public payable nonReentrant {
        require(!raffleEnded, "Raffle has ended. No more minting allowed.");
        require(msg.value == ticketPrice, "Incorrect ETH amount sent for ticket.");

        // Mint the new NFT to the caller
        _safeMint(msg.sender, nextTokenId);

        // Add the received ETH to the total prize pot
        totalPot += msg.value;

        // Emit an event for logging and front-end updates
        emit NFTMinted(msg.sender, nextTokenId, msg.value);

        // Increment for the next NFT. unchecked prevents overflow if nextTokenId exceeds max uint256 (highly unlikely).
        unchecked {
            nextTokenId++;
        }
    }

    /**
     * @dev Returns the URI for a given token ID. Marketplaces use this to display NFT metadata.
     * @param tokenId The ID of the NFT.
     * @return A string representing the token URI.
     */
    function tokenURI(uint256 tokenId) public view override returns (string memory) {
        _requireOwned(tokenId); // Ensures the tokenId exists and is valid
        // Assumes _baseTokenURI is something like "ipfs://YOUR_CID/"
        // and that metadata for each token is at "ipfs://YOUR_CID/{tokenId}.json"
        return string(abi.encodePacked(_baseTokenURI, tokenId.toString(), ".json"));
    }

    /**
     * @dev Initiates the random number request from Chainlink VRF.
     * This marks the end of the minting phase.
     * Only the contract owner can call this.
     */
    function requestRandomWinner() public onlyOwner nonReentrant {
        require(!raffleEnded, "Raffle draw already initiated or completed.");
        require(nextTokenId > 0, "No tickets minted yet to draw a winner from.");

        // Set raffleEnded to true immediately to prevent further minting
        raffleEnded = true;

        // Request randomness from Chainlink VRF Coordinator
        // This will trigger the fulfillRandomWords callback when the randomness is available.
        s_lastRequestId = i_vrfCoordinator.requestRandomWords(
            i_keyHash,
            i_subscriptionId,
            i_requestConfirmations,
            i_callbackGasLimit,
            NUM_RANDOM_WORDS
        );

        emit RandomnessRequested(s_lastRequestId, nextTokenId);
    }

    /**
     * @dev Callback function from Chainlink VRF. This is automatically called by the VRF Coordinator
     * after a random number has been generated. DO NOT call this function directly.
     * @param requestId The ID of the random request that was fulfilled.
     * @param randomWords An array of random numbers. We only requested one.
     */
    function fulfillRandomWords(
        uint256 requestId,
        uint256[] memory randomWords
    ) internal override {
        require(requestId == s_lastRequestId, "Incorrect requestId for fulfillRandomWords.");
        require(randomWords.length == NUM_RANDOM_WORDS, "Expected one random word.");

        // Use the random number to determine the winning ticket ID
        // The modulo operation ensures the ID is within the range of minted NFTs (0 to nextTokenId - 1)
        s_winningTicketId = randomWords[0] % nextTokenId;

        // Determine the current owner of the winning NFT
        // This is critical for secondary market trading. ownerOf() gives the current holder.
        address payable winnerAddress = payable(ownerOf(s_winningTicketId));

        // Calculate prize and fee
        uint256 feeAmount = totalPot / 10; // 10% fee
        uint256 prizeAmount = totalPot - feeAmount;

        // Transfer prize to the winner
        (bool successPrize, ) = winnerAddress.call{value: prizeAmount}("");
        require(successPrize, "Failed to send prize ETH to winner.");

        // Transfer fee to the owner
        (bool successFee, ) = owner().call{value: feeAmount}(""); // owner() is from Ownable
        require(successFee, "Failed to send fee ETH to owner.");

        // Reset totalPot (optional, depends if you want to reuse the contract for another raffle)
        totalPot = 0;

        // Emit event to announce the winner
        emit WinnerAnnounced(s_winningTicketId, winnerAddress, prizeAmount);
    }

    /**
     * @dev Allows the owner to withdraw any accumulated ETH that is not part of the raffle pot.
     * This is useful for accidental ETH sends or if there are other fee structures.
     */
    function withdrawExcessETH() public onlyOwner nonReentrant {
        uint256 contractBalance = address(this).balance;
        uint256 withdrawableAmount = contractBalance - totalPot;
        require(withdrawableAmount > 0, "No excess ETH to withdraw.");

        (bool success, ) = owner().call{value: withdrawableAmount}("");
        require(success, "Failed to withdraw excess ETH.");
    }
}
