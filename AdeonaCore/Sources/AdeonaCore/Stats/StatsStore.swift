// SPDX-License-Identifier: AGPL-3.0-or-later
// Adeona — statistiques, lot 1 : le dépôt local (CDC §10, cadrage du 06/12, T1).
// SQLite du système, sans bibliothèque tierce. Quatre tables : les échantillons de 30 s des
// interfaces et du tunnel, et leurs agrégats par heure. Heures en secondes UTC depuis 1970.
// Schéma 2 (12/12, test de débit F6) : une cinquième table, `speedtest`, un test par ligne, gardé
// aussi longtemps que les événements. Le passage de 1 à 2 n'ajoute qu'une table.
//
// Le dépôt est autoritaire pour ce qui concerne le Mac, mais l'app doit marcher sans lui : celui
// qui l'ouvre traite un échec comme « pas de statistiques », jamais comme une panne.
// Une instance s'utilise depuis un seul fil à la fois (l'app l'appelle depuis le fil principal).

import Foundation
import SQLite3

public struct StatsError: Error, Equatable, CustomStringConvertible {
    public var message: String
    public var description: String { message }
}

public final class StatsStore {
    /// Version du schéma, écrite dans `PRAGMA user_version`.
    public static let schemaVersion = 2

    static let schema = [
        """
        CREATE TABLE IF NOT EXISTS interface_sample (
            ts INTEGER NOT NULL, service TEXT NOT NULL, bsd TEXT NOT NULL, kind TEXT NOT NULL,
            usable INTEGER NOT NULL, carrier INTEGER NOT NULL, sent INTEGER NOT NULL, received INTEGER NOT NULL,
            rtt_min REAL, rtt_med REAL, rtt_max REAL, score INTEGER)
        """,
        "CREATE INDEX IF NOT EXISTS interface_sample_ts ON interface_sample (ts)",
        """
        CREATE TABLE IF NOT EXISTS tunnel_sample (
            ts INTEGER NOT NULL, carrier_service TEXT, sent INTEGER NOT NULL, received INTEGER NOT NULL,
            rtt_med REAL, rtt_max REAL, route TEXT)
        """,
        "CREATE INDEX IF NOT EXISTS tunnel_sample_ts ON tunnel_sample (ts)",
        """
        CREATE TABLE IF NOT EXISTS interface_hour (
            hour INTEGER NOT NULL, service TEXT NOT NULL, kind TEXT NOT NULL,
            rounds INTEGER NOT NULL, usable_rounds INTEGER NOT NULL, carrier_rounds INTEGER NOT NULL,
            sent INTEGER NOT NULL, received INTEGER NOT NULL,
            rtt_p50 REAL, rtt_p95 REAL, rtt_max REAL, score_med INTEGER,
            PRIMARY KEY (hour, service, kind))
        """,
        """
        CREATE TABLE IF NOT EXISTS tunnel_hour (
            hour INTEGER PRIMARY KEY, rounds INTEGER NOT NULL, sent INTEGER NOT NULL, received INTEGER NOT NULL,
            rtt_p50 REAL, rtt_p95 REAL, rtt_max REAL, hub_rounds INTEGER NOT NULL, direct_rounds INTEGER NOT NULL)
        """,
        """
        CREATE TABLE IF NOT EXISTS speedtest (
            ts INTEGER NOT NULL, service TEXT NOT NULL, kind TEXT NOT NULL, nature TEXT NOT NULL,
            down_mbps REAL, up_mbps REAL, down_bytes INTEGER NOT NULL, up_bytes INTEGER NOT NULL,
            idle_rtt REAL, loaded_rtt REAL, failure TEXT)
        """,
        "CREATE INDEX IF NOT EXISTS speedtest_ts ON speedtest (ts)",
    ]

    private var db: OpaquePointer?

    /// Ouvre le dépôt, le crée au besoin. `":memory:"` pour les tests.
    public init(path: String) throws {
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard code == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "ouverture impossible (code \(code))"
            sqlite3_close(handle)
            throw StatsError(message: message)
        }
        db = handle
        // WAL : une lecture (la page Statistiques) ne bloque pas l'écriture du tour suivant.
        try run("PRAGMA journal_mode = WAL")
        let found = try rows("PRAGMA user_version").first?.first?.int ?? 0
        guard found <= Self.schemaVersion else {
            throw StatsError(message: "dépôt écrit par une version plus récente (schéma \(found))")
        }
        for statement in Self.schema { try run(statement) }
        try run("PRAGMA user_version = \(Self.schemaVersion)")
    }

    deinit {
        sqlite3_close(db)
    }

    // MARK: - Écriture

    public func insert(_ samples: [InterfaceSample]) throws {
        guard !samples.isEmpty else { return }
        try transaction {
            for s in samples {
                try run("INSERT INTO interface_sample VALUES (?,?,?,?,?,?,?,?,?,?,?,?)",
                        [.time(s.at), .text(s.service), .text(s.bsdName), .text(s.kind.rawValue), .bool(s.usable), .bool(s.carrier),
                         .int(s.sent), .int(s.received), .real(s.rttMinMs), .real(s.rttMedianMs), .real(s.rttMaxMs), .int(s.score)])
            }
        }
    }

    public func insert(_ s: TunnelSample) throws {
        try run("INSERT INTO tunnel_sample VALUES (?,?,?,?,?,?,?)",
                [.time(s.at), .text(s.carrierService), .int(s.sent), .int(s.received), .real(s.rttMedianMs), .real(s.rttMaxMs),
                 .text(s.route?.rawValue)])
    }

    public func insert(_ r: SpeedtestResult) throws {
        try run("INSERT INTO speedtest VALUES (?,?,?,?,?,?,?,?,?,?,?)",
                [.time(r.at), .text(r.service), .text(r.kind.rawValue), .text(r.nature.rawValue), .real(r.downMbps), .real(r.upMbps),
                 .int(r.downBytes), .int(r.upBytes), .real(r.idleRttMs), .real(r.loadedRttMs), .text(r.failure)])
    }

    // MARK: - Lecture (`from` inclus, `to` exclu)

    /// Tests de débit, le plus récent d'abord.
    public func speedtests(from: Date, to: Date) throws -> [SpeedtestResult] {
        try rows("SELECT ts, service, kind, nature, down_mbps, up_mbps, down_bytes, up_bytes, idle_rtt, loaded_rtt, failure FROM speedtest WHERE ts >= ? AND ts < ? ORDER BY ts DESC",
                 [.time(from), .time(to)]).map { r in
            SpeedtestResult(at: r[0].date, service: r[1].string ?? "", kind: InterfaceKind(rawValue: r[2].string ?? "") ?? .other,
                            nature: SpeedtestNature(rawValue: r[3].string ?? "") ?? .publicInternet,
                            downMbps: r[4].double, upMbps: r[5].double, downBytes: r[6].int ?? 0, upBytes: r[7].int ?? 0,
                            idleRttMs: r[8].double, loadedRttMs: r[9].double, failure: r[10].string)
        }
    }

    /// Le dernier test de chaque service et de chaque nature, quelle que soit sa date.
    public func latestSpeedtests() throws -> [SpeedtestResult] {
        let all = try speedtests(from: Date(timeIntervalSince1970: 0), to: Date.distantFuture)
        var seen = Set<String>()
        return all.filter { seen.insert($0.service + "\u{1F}" + $0.nature.rawValue).inserted }
    }

    public func interfaceSamples(from: Date, to: Date) throws -> [InterfaceSample] {
        try rows("SELECT ts, service, bsd, kind, usable, carrier, sent, received, rtt_min, rtt_med, rtt_max, score FROM interface_sample WHERE ts >= ? AND ts < ? ORDER BY ts, service",
                 [.time(from), .time(to)]).map { r in
            InterfaceSample(at: r[0].date, service: r[1].string ?? "", bsdName: r[2].string ?? "",
                            kind: InterfaceKind(rawValue: r[3].string ?? "") ?? .other,
                            usable: r[4].int == 1, carrier: r[5].int == 1, sent: r[6].int ?? 0, received: r[7].int ?? 0,
                            rttMinMs: r[8].double, rttMedianMs: r[9].double, rttMaxMs: r[10].double, score: r[11].int)
        }
    }

    public func tunnelSamples(from: Date, to: Date) throws -> [TunnelSample] {
        try rows("SELECT ts, carrier_service, sent, received, rtt_med, rtt_max, route FROM tunnel_sample WHERE ts >= ? AND ts < ? ORDER BY ts",
                 [.time(from), .time(to)]).map { r in
            TunnelSample(at: r[0].date, carrierService: r[1].string, sent: r[2].int ?? 0, received: r[3].int ?? 0,
                         rttMedianMs: r[4].double, rttMaxMs: r[5].double, route: r[6].string.flatMap(StatsRoute.init(rawValue:)))
        }
    }

    public func interfaceHours(from: Date, to: Date) throws -> [InterfaceHour] {
        try rows("SELECT hour, service, kind, rounds, usable_rounds, carrier_rounds, sent, received, rtt_p50, rtt_p95, rtt_max, score_med FROM interface_hour WHERE hour >= ? AND hour < ? ORDER BY hour, service, kind",
                 [.time(from), .time(to)]).map { r in
            InterfaceHour(hour: r[0].date, service: r[1].string ?? "", kind: InterfaceKind(rawValue: r[2].string ?? "") ?? .other,
                          rounds: r[3].int ?? 0, usableRounds: r[4].int ?? 0, carrierRounds: r[5].int ?? 0,
                          sent: r[6].int ?? 0, received: r[7].int ?? 0,
                          rttP50Ms: r[8].double, rttP95Ms: r[9].double, rttMaxMs: r[10].double, scoreMedian: r[11].int)
        }
    }

    public func tunnelHours(from: Date, to: Date) throws -> [TunnelHour] {
        try rows("SELECT hour, rounds, sent, received, rtt_p50, rtt_p95, rtt_max, hub_rounds, direct_rounds FROM tunnel_hour WHERE hour >= ? AND hour < ? ORDER BY hour",
                 [.time(from), .time(to)]).map { r in
            TunnelHour(hour: r[0].date, rounds: r[1].int ?? 0, sent: r[2].int ?? 0, received: r[3].int ?? 0,
                       rttP50Ms: r[4].double, rttP95Ms: r[5].double, rttMaxMs: r[6].double,
                       hubRounds: r[7].int ?? 0, directRounds: r[8].int ?? 0)
        }
    }

    /// Dernière heure agrégée de chaque table ; `nil` si aucune.
    public func lastAggregatedHours() throws -> (interface: Date?, tunnel: Date?) {
        let interface = try rows("SELECT MAX(hour) FROM interface_hour").first?.first?.int
        let tunnel = try rows("SELECT MAX(hour) FROM tunnel_hour").first?.first?.int
        return (interface.map { Date(timeIntervalSince1970: TimeInterval($0)) }, tunnel.map { Date(timeIntervalSince1970: TimeInterval($0)) })
    }

    /// Première et dernière mesure d'interface du dépôt, agrégats compris ; `nil` s'il est vide.
    public func measureBounds() throws -> (first: Date?, last: Date?) {
        let raw = try rows("SELECT MIN(ts), MAX(ts) FROM interface_sample").first ?? []
        let hourly = try rows("SELECT MIN(hour), MAX(hour) FROM interface_hour").first ?? []
        // Un agrégat est daté du DÉBUT de son heure : il ne fait reculer la première mesure que s'il
        // est d'une heure antérieure à celle du premier échantillon encore gardé.
        var firsts = [raw.first?.int].compactMap { $0 }
        if let hour = hourly.first?.int, firsts.first.map({ hour < $0 - $0 % 3600 }) ?? true { firsts.append(hour) }
        let lasts = [raw.last?.int, hourly.last?.int].compactMap { $0 }
        return (firsts.min().map { Date(timeIntervalSince1970: TimeInterval($0)) },
                lasts.max().map { Date(timeIntervalSince1970: TimeInterval($0)) })
    }

    // MARK: - Entretien

    public struct Maintenance: Sendable, Equatable {
        /// Lignes d'agrégat écrites (créées ou recalculées).
        public var hoursWritten: Int
        /// Lignes retirées, bruts et agrégats confondus.
        public var rowsPurged: Int
    }

    /// Agrège les heures PLEINES qui ne le sont pas encore, puis retire ce qui a dépassé la
    /// rétention. Sans danger à répéter : la dernière heure agrégée est recalculée à l'identique.
    /// L'agrégation passe avant la purge, donc un échantillon n'est jamais retiré sans avoir compté.
    @discardableResult
    public func maintain(now: Date, retention: StatsRetention = .standard) throws -> Maintenance {
        let currentHour = StatsRollup.hourStart(now)
        var written = 0
        var purged = 0
        try transaction {
            let lastInterface = try rows("SELECT MAX(hour) FROM interface_hour").first?.first?.int ?? 0
            let interfaceHours = StatsRollup.interfaceHours(
                try interfaceSamples(from: Date(timeIntervalSince1970: TimeInterval(lastInterface)), to: currentHour))
            for h in interfaceHours {
                try run("INSERT OR REPLACE INTO interface_hour VALUES (?,?,?,?,?,?,?,?,?,?,?,?)",
                        [.time(h.hour), .text(h.service), .text(h.kind.rawValue), .int(h.rounds), .int(h.usableRounds), .int(h.carrierRounds),
                         .int(h.sent), .int(h.received), .real(h.rttP50Ms), .real(h.rttP95Ms), .real(h.rttMaxMs), .int(h.scoreMedian)])
            }
            let lastTunnel = try rows("SELECT MAX(hour) FROM tunnel_hour").first?.first?.int ?? 0
            let tunnelHours = StatsRollup.tunnelHours(
                try tunnelSamples(from: Date(timeIntervalSince1970: TimeInterval(lastTunnel)), to: currentHour))
            for h in tunnelHours {
                try run("INSERT OR REPLACE INTO tunnel_hour VALUES (?,?,?,?,?,?,?,?,?)",
                        [.time(h.hour), .int(h.rounds), .int(h.sent), .int(h.received), .real(h.rttP50Ms), .real(h.rttP95Ms), .real(h.rttMaxMs),
                         .int(h.hubRounds), .int(h.directRounds)])
            }
            written = interfaceHours.count + tunnelHours.count

            let rawLimit = Value.time(now.addingTimeInterval(-retention.raw))
            let hourlyLimit = Value.time(now.addingTimeInterval(-retention.hourly))
            let testLimit = Value.time(now.addingTimeInterval(-retention.events))
            for (table, column, limit) in [("interface_sample", "ts", rawLimit), ("tunnel_sample", "ts", rawLimit),
                                           ("interface_hour", "hour", hourlyLimit), ("tunnel_hour", "hour", hourlyLimit),
                                           ("speedtest", "ts", testLimit)] {
                try run("DELETE FROM \(table) WHERE \(column) < ?", [limit])
                purged += Int(sqlite3_changes(db))
            }
        }
        return Maintenance(hoursWritten: written, rowsPurged: purged)
    }

    // MARK: - SQLite

    enum Value: Equatable {
        case null
        case integer(Int64)
        case number(Double)
        case string(String)

        static func time(_ date: Date) -> Value { .integer(Int64(date.timeIntervalSince1970.rounded(.down))) }
        static func bool(_ value: Bool) -> Value { .integer(value ? 1 : 0) }
        static func int(_ value: Int?) -> Value { value.map { .integer(Int64($0)) } ?? .null }
        static func real(_ value: Double?) -> Value { value.map { .number($0) } ?? .null }
        static func text(_ value: String?) -> Value { value.map { .string($0) } ?? .null }

        var int: Int? {
            if case .integer(let value) = self { return Int(value) }
            return nil
        }
        var double: Double? {
            switch self {
            case .number(let value): return value
            case .integer(let value): return Double(value)
            default: return nil
            }
        }
        var string: String? {
            if case .string(let value) = self { return value }
            return nil
        }
        var date: Date { Date(timeIntervalSince1970: TimeInterval(int ?? 0)) }
    }

    /// SQLite doit copier les textes liés : la chaîne Swift ne vit que le temps de l'appel.
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private var lastMessage: String {
        db.map { String(cString: sqlite3_errmsg($0)) } ?? "dépôt fermé"
    }

    private func transaction(_ body: () throws -> Void) throws {
        try run("BEGIN IMMEDIATE")
        do {
            try body()
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    private func run(_ sql: String, _ values: [Value] = []) throws {
        _ = try rows(sql, values)
    }

    private func rows(_ sql: String, _ values: [Value] = []) throws -> [[Value]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw StatsError(message: lastMessage)
        }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let code: Int32
            switch value {
            case .null: code = sqlite3_bind_null(statement, index)
            case .integer(let v): code = sqlite3_bind_int64(statement, index, v)
            case .number(let v): code = sqlite3_bind_double(statement, index, v)
            case .string(let v): code = sqlite3_bind_text(statement, index, v, -1, Self.transient)
            }
            guard code == SQLITE_OK else { throw StatsError(message: lastMessage) }
        }
        var result: [[Value]] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw StatsError(message: lastMessage) }
            result.append((0..<sqlite3_column_count(statement)).map { column in
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER: return .integer(sqlite3_column_int64(statement, column))
                case SQLITE_FLOAT: return .number(sqlite3_column_double(statement, column))
                case SQLITE_TEXT: return .string(String(cString: sqlite3_column_text(statement, column)))
                default: return .null
                }
            })
        }
        return result
    }
}
