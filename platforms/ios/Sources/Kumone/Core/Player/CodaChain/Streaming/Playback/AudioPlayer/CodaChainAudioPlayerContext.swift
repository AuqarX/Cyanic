// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/Playback/AudioPlayer/AudioPlayerContext.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
//
//  Created by Dimitrios Chatzieleftheriou on 16/06/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation

final class CodaChainAudioPlayerContext {
    var stopReason: CodaChainAtomic<CodaChainAudioPlayerStopReason>

    var state: CodaChainAtomic<CodaChainAudioPlayerState>
    var stateChanged: ((_ oldState: CodaChainAudioPlayerState, _ newState: CodaChainAudioPlayerState) -> Void)?

    var muted: CodaChainAtomic<Bool>

    var internalState: CodaChainAudioPlayer.InternalState {
        playerInternalState.value
    }

    let entriesLock: CodaChainUnfairLock
    var audioReadingEntry: CodaChainAudioEntry?
    var audioPlayingEntry: CodaChainAudioEntry?

    /// This is the player's internal state to use
    /// - NOTE: Do not use directly instead use the `internalState` to set and get the property
    /// or the `setInternalState(to:when:)`method
    private var playerInternalState = CodaChainAtomic<CodaChainAudioPlayer.InternalState>(.initial)

    init() {
        stopReason = CodaChainAtomic<CodaChainAudioPlayerStopReason>(.none)
        state = CodaChainAtomic<CodaChainAudioPlayerState>(.ready)
        muted = CodaChainAtomic<Bool>(false)
        entriesLock = CodaChainUnfairLock()
    }

    /// Sets the internal state if given the `inState` will be evaluated before assignment occurs.
    /// This also convenvienlty sets the `stopReason` as well
    /// - parameter state: The new `PlayerInternalState`
    /// - parameter inState: If the `inState` expression is not nil, the internalState will be set if the evaluated expression is `true`
    /// - NOTE: This sets the underlying `__playerInternalState` variable
    func setInternalState(to state: CodaChainAudioPlayer.InternalState,
                          when inState: ((CodaChainAudioPlayer.InternalState) -> Bool)? = nil)
    {
        let newValues = codaChainPlayerStateAndStopReason(for: state)
        if let stopReason = newValues.stopReason {
            self.stopReason.write { $0 = stopReason }
        }
        guard state != internalState else { return }
        if let inState = inState, !inState(internalState) {
            return
        }
        playerInternalState.write { $0 = state }
        let previousPlayerState = self.state.value
        if newValues.state != previousPlayerState {
            self.state.write { $0 = newValues.state }
            stateChanged?(previousPlayerState, newValues.state)
        }
    }
}
