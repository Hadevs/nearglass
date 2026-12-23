import Foundation
import Network

/// Where to find a host.
public struct HostAddress: Hashable, Sendable {
    private enum Place: Hashable {
        case endpoint(NWEndpoint)
        case nearby(name: String?)
    }

    private let place: Place

    /// The first host found with Bonjour, or the one with that name. Waits until it shows up.
    public static func nearby(named name: String? = nil) -> Self { Self(place: .nearby(name: name)) }

    public static func host(_ host: String, port: UInt16) -> Self {
        Self(place: .endpoint(.hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? .any)))
    }

    public static func endpoint(_ endpoint: NWEndpoint) -> Self { Self(place: .endpoint(endpoint)) }

    func resolved() async throws -> NWEndpoint {
        switch place {
        case .endpoint(let endpoint):
            return endpoint
        case .nearby(let name):
            for try await hosts in DiscoveredHost.discover() {
                guard let host = hosts.first(where: { name == nil || $0.name == name }) else { continue }
                return try await host.address.resolved()
            }
            throw CancellationError()
        }
    }
}

/// A host on the local network.
public struct DiscoveredHost: Hashable, Identifiable, Sendable {
    public let name: String
    public let address: HostAddress

    public var id: HostAddress { address }

    /// The hosts that can be seen right now, sorted by name, again after every change.
    /// Ends with the iteration.
    ///
    /// An iOS app needs `NSLocalNetworkUsageDescription`, and `_nearglass._tcp` under
    /// `NSBonjourServices`, in its Info.plist.
    public static func discover() -> AsyncThrowingStream<[DiscoveredHost], any Error> {
        let (hosts, sink) = AsyncThrowingStream.makeStream(of: [DiscoveredHost].self, bufferingPolicy: .bufferingNewest(1))
        let browser = NWBrowser(for: .bonjour(type: Wire.bonjourType, domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { @Sendable results, _ in
            let found = results.compactMap { result -> DiscoveredHost? in
                guard case .service(let name, _, _, _) = result.endpoint else { return nil }
                return DiscoveredHost(name: name, address: .endpoint(result.endpoint))
            }
            sink.yield(found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
        }
        browser.stateUpdateHandler = { @Sendable state in
            if case .failed(let error) = state { sink.finish(throwing: error) }
        }
        sink.onTermination = { @Sendable _ in browser.cancel() }
        browser.start(queue: DispatchQueue(label: "nearglass.browser"))
        return hosts
    }
}
