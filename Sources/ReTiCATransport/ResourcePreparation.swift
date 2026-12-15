import Foundation
import ComposableArchitecture
import ReTiCA

/// The finished pieces of one outbound Resource segment: everything `ResourceTransfer` needs to
/// advertise it and serve its parts.
///
/// Making them is the heavy part of sending a Resource. bzip2 over the payload is 95 to 99 percent
/// of it (about 60 to 120 ms for one megabyte in a Release build, several times that in Debug), and
/// the rest is the encryption, the part split and the hashes. So it is a pure function of a
/// `Request` (`make`), which `ResourcePreparer` runs away from the main thread; the reducer is
/// handed the finished value in `ResourceTransfer.Action.prepared`.
public struct ResourcePreparation: Equatable, Sendable {
    /// The encrypted stream cut into parts of the link's `sdu`.
    public var parts: [Data]
    /// `Resource.mapHash` of each part, in part order.
    public var partMapHashes: [Data]
    /// The resource hash, over the ORIGINAL data and the random hash.
    public var resourceHash: Data
    /// The proof the receiver returns once it has the whole segment.
    public var expectedProof: Data
    public var advertisement: ResourceAdvertisement

    /// What one segment is made from. A value, so it can cross to another thread and wait in state.
    public struct Request: Equatable, Sendable {
        public var data: Data
        public var sessionKey: Data
        public var prefix: Data
        public var randomHash: Data
        public var sdu: Int
        public var requestID: Data?
        public var isResponse: Bool
        public var segmentIndex: UInt64
        public var totalSegments: UInt64
        /// The first segment's hash for a later segment of a split; nil: this segment's own.
        public var originalHash: Data?
        /// The whole object's size for a split; nil: this segment's own.
        public var totalDataSize: UInt64?

        public init(data: Data, sessionKey: Data, prefix: Data, randomHash: Data, sdu: Int,
                    requestID: Data? = nil, isResponse: Bool = false, segmentIndex: UInt64 = 1,
                    totalSegments: UInt64 = 1, originalHash: Data? = nil, totalDataSize: UInt64? = nil) {
            self.data = data
            self.sessionKey = sessionKey
            self.prefix = prefix
            self.randomHash = randomHash
            self.sdu = sdu
            self.requestID = requestID
            self.isResponse = isResponse
            self.segmentIndex = segmentIndex
            self.totalSegments = totalSegments
            self.originalHash = originalHash
            self.totalDataSize = totalDataSize
        }

        /// The resource hash this request's preparation will carry. One SHA-256 over the data, so a
        /// sender can be named (cancelled, reported) before it is prepared.
        public var resourceHash: Data { Resource.resourceHash(data: data, randomHash: randomHash) }
        /// What the advertisement's request and response flags will say.
        public var isRequest: Bool { requestID != nil && !isResponse }
        public var isSplit: Bool { totalSegments > 1 }
    }

    /// Counts `make` calls within a task-local scope (`$counter`), and how many of them ran on the
    /// main thread.
    ///
    /// **Why this seam is in production code.** Where a Resource is prepared is invisible in every
    /// outcome: the same advertisement and the same parts leave whether the reducer made them or was
    /// handed them. The only difference is which thread did the work, and a wall-clock assertion on
    /// that would flake. So the work is counted, as `LXStamper.workblockCounter` counts stamp
    /// derivations: a test binds a counter around one reducer call and asserts none ran inside it.
    public final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var made = 0
        private var madeOnMain = 0
        public init() {}
        /// Preparations made within the scope.
        public var count: Int { lock.lock(); defer { lock.unlock() }; return made }
        /// Those of them that ran on the main thread.
        public var onMainThread: Int { lock.lock(); defer { lock.unlock() }; return madeOnMain }
        fileprivate func record() {
            let main = Thread.isMainThread
            lock.lock()
            made += 1
            if main { madeOnMain += 1 }
            lock.unlock()
        }
    }

    /// Unbound (nil) in production: one task-local read per preparation.
    @TaskLocal public static var counter: Counter?

    /// Build the segment: compress, encrypt, cut into parts, hash, advertise. Pure apart from the
    /// encryption's random IV, and safe to call from any thread.
    ///
    /// The payload is compressed before encryption and the compressed form used only when it is
    /// actually smaller (matches RNS). The resource hash and `dataSize` stay over the ORIGINAL data.
    public static func make(_ request: Request) -> ResourcePreparation {
        counter?.record()
        let data = request.data
        let compressed = Bzip2.compress(data)
        let didCompress = (compressed?.count ?? .max) < data.count
        let payload = didCompress ? compressed! : data
        let stream = Resource.buildStream(data: payload, prefix: request.prefix, sessionKey: request.sessionKey)
        let chunks = Resource.parts(stream: stream, sdu: request.sdu)
        let mapHashes = chunks.map { Resource.mapHash(chunk: $0, randomHash: request.randomHash) }
        let h = Resource.resourceHash(data: data, randomHash: request.randomHash)
        let flags: UInt8 = 0x01 | (didCompress ? 0x02 : 0) | (request.totalSegments > 1 ? 0x04 : 0)
                                | (request.requestID != nil ? (request.isResponse ? 0x10 : 0x08) : 0)
        let advertisement = ResourceAdvertisement(
            transferSize: UInt64(stream.count), dataSize: request.totalDataSize ?? UInt64(data.count),
            numberOfParts: UInt64(chunks.count), hash: h, randomHash: request.randomHash,
            originalHash: request.originalHash ?? h,
            segmentIndex: request.segmentIndex, totalSegments: request.totalSegments,
            requestID: request.requestID, flags: flags,
            hashmap: mapHashes.prefix(Resource.hashmapMaxLen).reduce(Data()) { $0 + $1 })
        return ResourcePreparation(parts: chunks, partMapHashes: mapHashes, resourceHash: h,
                                   expectedProof: Resource.expectedProof(data: data, hash: h),
                                   advertisement: advertisement)
    }

    /// `make`, on the concurrent executor: never on the caller's actor, so never on the main thread.
    @concurrent
    public static func makeOffMain(_ request: Request) async -> ResourcePreparation {
        make(request)
    }
}

/// How `ResourceTransfer` has an outbound Resource prepared: the effect that ends by handing the
/// reducer the finished value.
///
/// Live (`offMain`) it is `ResourcePreparation.makeOffMain`: the work leaves the main thread and the
/// value comes back in a later action. In a test (`inPlace`) the value is made where the effect is
/// asked for and comes back before the same `store.send` returns, so a test's order of events does
/// not depend on a thread or on how long bzip2 takes; the reducer still goes through the same
/// `advertise` then `prepared` steps. A test that is about the wait replaces it with an effect it
/// holds open, and a test that is about where the work runs names `offMain`.
///
/// Contract: the effect sends `ResourcePreparation.make(request)`'s value exactly once, or nothing if
/// it is cancelled first.
public struct ResourcePreparer: Sendable {
    public var prepare: @Sendable (_ request: ResourcePreparation.Request) -> Effect<ResourcePreparation>

    public init(prepare: @escaping @Sendable (_ request: ResourcePreparation.Request) -> Effect<ResourcePreparation>) {
        self.prepare = prepare
    }

    /// Prepares on the concurrent executor; nothing is made until the effect runs.
    public static let offMain = ResourcePreparer { request in
        .run { send in await send(await ResourcePreparation.makeOffMain(request)) }
    }

    /// Prepares at once, on the caller's thread, and delivers within the same `store.send`.
    public static let inPlace = ResourcePreparer { request in
        .send(ResourcePreparation.make(request))
    }
}

extension ResourcePreparer: DependencyKey {
    public static let liveValue = offMain
    public static let testValue = inPlace
    public static let previewValue = offMain
}

extension DependencyValues {
    /// Where an outbound Resource is prepared (see `ResourcePreparer`).
    public var resourcePreparer: ResourcePreparer {
        get { self[ResourcePreparer.self] }
        set { self[ResourcePreparer.self] = newValue }
    }
}
