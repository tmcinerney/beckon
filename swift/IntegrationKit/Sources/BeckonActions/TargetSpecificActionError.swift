/// Withdraws only the failing destination when the provider can still trust
/// the other destinations it reviewed. Unverified failures keep the provider's
/// normal withdrawal behavior.
public protocol TargetSpecificActionError: Error {
    var isTargetSpecific: Bool { get }
}
