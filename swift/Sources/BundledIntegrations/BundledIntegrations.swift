import AppActivation
import BeckonActions
import PadFileCompatibility
#if !CORE_ONLY
import ClaudeFocus
import OrcaFocus
import RexFocus
#endif

@MainActor
package enum BundledIntegrations {
    package static var native: [any ActionProvider] {
        [FocusAppActions(), ShortcutActions(), HeldShortcutActions(),
         HeldShortcutActions(savedID: LegacyShortcut.id, decode: LegacyShortcut.chord)]
    }

    package static var available: [Integration] {
        #if CORE_ONLY
        []
        #else
        [RexActions.integration, OrcaActions.integration, ClaudeActions.integration]
        #endif
    }

    package static func additional() async -> [Integration] {
        #if CORE_ONLY
        return []
        #else
        return await RemoteRexActions.savedComputers()
        #endif
    }
}
