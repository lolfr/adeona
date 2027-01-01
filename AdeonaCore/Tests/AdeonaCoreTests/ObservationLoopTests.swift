// SPDX-License-Identifier: AGPL-3.0-or-later

import Observation
import Testing
@testable import AdeonaCore

@MainActor
struct ObservationLoopTests {
    /// Même montage que l'app : un état gardé, et une étiquette dérivée de cet état.
    @MainActor @Observable
    final class Model {
        var source = 0
        var stored: Int?
        var label: String?
        @ObservationIgnored var stateReads = 0
        @ObservationIgnored var labelReads = 0

        func startTracking() {
            ObservationLoop.start(self) { model in
                model.stateReads += 1
                return model.source
            } apply: { model, value in
                if value != model.stored { model.stored = value }
            }
            ObservationLoop.start(self) { model in
                model.labelReads += 1
                return "\(model.stored ?? -1)"
            } apply: { model, value in
                if value != model.label { model.label = value }
            }
        }
    }

    /// Laisse passer les tâches du fil principal jusqu'à ce que `condition` soit vraie.
    private func settle(until condition: () -> Bool) async {
        for _ in 0..<1000 where !condition() { await Task.yield() }
        // Quelques tours de plus : un abonné en trop se manifesterait ici.
        for _ in 0..<20 { await Task.yield() }
    }

    @Test func firstValueIsAppliedImmediately() {
        let model = Model()
        model.startTracking()
        #expect(model.stored == 0)
        #expect(model.label == "0")
    }

    /// Le coût d'un changement ne dépend pas du nombre de changements déjà vus.
    @Test func eachChangeCostsOneReadHoweverManyCameBefore() async {
        let model = Model()
        model.startTracking()
        for step in 1...200 {
            let (stateBefore, labelBefore) = (model.stateReads, model.labelReads)
            model.source = step
            await settle { model.label == "\(step)" }
            #expect(model.label == "\(step)")
            #expect(model.stateReads - stateBefore == 1, "état, changement \(step)")
            #expect(model.labelReads - labelBefore == 1, "étiquette, changement \(step)")
        }
    }

    @Test func loopDoesNotKeepItsOwnerAlive() async {
        var model: Model? = Model()
        weak let released = model
        model?.startTracking()
        model?.source = 1
        await settle { model?.label == "1" }
        model = nil
        #expect(released == nil)
    }
}
