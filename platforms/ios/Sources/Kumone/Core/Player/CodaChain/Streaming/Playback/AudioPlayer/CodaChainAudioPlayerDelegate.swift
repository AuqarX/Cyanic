// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/Playback/AudioPlayer/AudioPlayerDelegate.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
//
//  Created by Dimitrios Chatzieleftheriou on 03/08/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation

public protocol CodaChainAudioPlayerDelegate: AnyObject {
    /// Tells the delegate that the player started player
    func audioPlayerDidStartPlaying(player: CodaChainAudioPlayer, with entryId: CodaChainAudioEntryId)

    /// Tells the delegate that the player finished buffering for an entry.
    /// - note: May be called multiple times when seek is requested
    func audioPlayerDidFinishBuffering(player: CodaChainAudioPlayer, with entryId: CodaChainAudioEntryId)

    /// Tells the delegate that the state has changed passing both the new state and previous.
    func audioPlayerStateChanged(player: CodaChainAudioPlayer, with newState: CodaChainAudioPlayerState, previous: CodaChainAudioPlayerState)

    /// Tells the delegate that an entry has finished
    func audioPlayerDidFinishPlaying(player: CodaChainAudioPlayer,
                                     entryId: CodaChainAudioEntryId,
                                     stopReason: CodaChainAudioPlayerStopReason,
                                     progress: Double,
                                     duration: Double)
    /// Tells the delegate when an unexpected error occurred.
    /// - note: Probably a good time to recreate the player when this occurs
    func audioPlayerUnexpectedError(player: CodaChainAudioPlayer, error: CodaChainAudioPlayerError)

    /// Tells the delegate when cancel occurs, usually due to a stop or play (new source)
    func audioPlayerDidCancel(player: CodaChainAudioPlayer, queuedItems: [CodaChainAudioEntryId])

    /// Tells the delegate when a metadata read occurred from the stream.
    func audioPlayerDidReadMetadata(player: CodaChainAudioPlayer, metadata: [String: String])
}
