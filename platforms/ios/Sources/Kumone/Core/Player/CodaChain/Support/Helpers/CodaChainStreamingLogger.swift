// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/Support/Helpers/StreamingLogger.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
//
//  Created by Dimitrios Chatzieleftheriou on 28/07/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation
import os

private let loggingSubsystem = "audio.streaming.log"

enum CodaChainStreamingLogger {
    private static let audioRendering = OSLog(subsystem: loggingSubsystem, category: "audio.rendering")
    private static let networking = OSLog(subsystem: loggingSubsystem, category: "audio.networking")
    private static let generic = OSLog(subsystem: loggingSubsystem, category: "audio.streaming.generic")

    /// Defines is the the logger displays any logs
    static var isEnabled = true

    enum Category: CaseIterable {
        case audioRendering
        case networking
        case generic

        func toOSLog() -> OSLog {
            switch self {
            case .audioRendering: return CodaChainStreamingLogger.audioRendering
            case .networking: return CodaChainStreamingLogger.networking
            case .generic: return CodaChainStreamingLogger.generic
            }
        }

        /// The `DiagnosticLogStore` category this logger category
        /// forwards under (Cyanic port).
        var journalCategory: String {
            switch self {
            case .audioRendering: return CodaChainLog.engineCategory
            case .networking: return CodaChainLog.networkCategory
            case .generic: return CodaChainLog.engineCategory
            }
        }
    }

    static func error(_ message: StaticString, category: Category, args: CVarArg...) {
        process(message, category: category, type: .error, args: args)
    }

    static func error(_ message: StaticString, category: Category) {
        error(message, category: category, args: [])
    }

    static func debug(_ message: StaticString, category: Category, args: CVarArg...) {
        process(message, category: category, type: .debug, args: args)
    }

    static func debug(_ message: StaticString, category: Category) {
        debug(message, category: category, args: [])
    }

    private static func process(_ message: StaticString, category: Category, type: OSLogType, args: CVarArg...) {
        guard isEnabled else { return }
        os_log(message, log: category.toOSLog(), type: type, args)
        // Cyanic port: error lines also reach the diagnostic journal
        // (Settings › 诊断日志) through CodaChainLog; debug lines stay
        // in OSLog so the 500-entry journal is not flooded.
        if type == .error {
            let rendered = args.isEmpty
                ? "\(message)"
                : String(format: "\(message)", arguments: args)
            CodaChainLog.error(category: category.journalCategory, message: rendered)
        }
    }
}
