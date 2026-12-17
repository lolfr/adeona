// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Point d'entrée de la System Extension. Contrairement à une App Extension, une System
// Extension est un exécutable à part entière : on remet la main au système, qui instancie
// la classe déclarée dans NEProviderClasses (Info.plist) quand le tunnel démarre.

import Foundation
import NetworkExtension

autoreleasepool {
    NEProvider.startSystemExtensionMode()
}

dispatchMain()
