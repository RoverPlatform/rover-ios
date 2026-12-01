// Copyright (c) 2020-present, Rover Labs, Inc. All rights reserved.
// You are hereby granted a non-exclusive, worldwide, royalty-free license to use,
// copy, modify, and distribute this software in source code or binary form for use
// in connection with the web services and APIs provided by Rover.
//
// This copyright notice shall be included in all copies or substantial portions of
// the software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS
// FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
// COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER
// IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN
// CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

import Combine
import RoverData
import RoverFoundation
import SwiftUI

struct DataSourceView: View {
    var dataSource: RoverExperiences.DataSource
    var dataSourceUrlString: String? {
        return dataSource.url.evaluatingExpressions(
            data: parentData,
            urlParameters: urlParameters,
            userInfo: userInfo,
            deviceContext: deviceContext
        )
    }

    @Environment(\.data) private var parentData
    @Environment(\.urlParameters) private var urlParameters
    @Environment(\.userInfo) private var userInfo
    @Environment(\.deviceContext) private var deviceContext
    @Environment(\.authorizers) private var authorizers
    @Environment(\.experienceManager) private var experienceManager
    @Environment(\.screenViewController) private var screenViewController

    // Bumped by pull to refresh, which restarts the fetch loop.
    @State private var refreshGeneration = 0

    @StateObject private var loop = DataSourceLoop()

    var body: some View {
        let key = fetchKey
        // Not `.task(id:)`: it runs only once a view appears, and while loading the children can
        // render no views at all (a Collection with no data yet), so the first fetch never started.
        // `onReceive` subscribes whether or not there is anything to show.
        content
            .onReceive(dataSource.objectWillChange) {
                refreshGeneration += 1
            }
            .onReceive(Just(key)) { [screenViewController] key in
                loop.run(
                    key,
                    authContext: experienceManager!.authContext,
                    authorizers: authorizers,
                    pollInterval: dataSource.pollInterval,
                    isOnScreen: { Self.isOnScreen(screenViewController) }
                )
            }
    }

    @ViewBuilder
    private var content: some View {
        if let fetchedData = loop.fetchedData {
            ForEach(layers) {
                LayerView(layer: $0)
            }
            .environment(\.data, fetchedData)
        } else {
            redactedView
        }
    }

    private var fetchKey: FetchKey? {
        guard let urlString = dataSourceUrlString, let url = URL(string: urlString) else {
            return nil
        }

        var request = URLRequest(url: url)
        request.httpMethod = dataSource.httpMethod.rawValue

        request.httpBody = dataSource.httpBody?
            .evaluatingExpressions(
                data: parentData,
                urlParameters: urlParameters,
                userInfo: userInfo,
                deviceContext: deviceContext
            )?
            .data(using: .utf8)

        request.allHTTPHeaderFields = dataSource.headers.reduce(nil) { result, header in
            guard
                let value = header.value.evaluatingExpressions(
                    data: parentData,
                    urlParameters: urlParameters,
                    userInfo: userInfo,
                    deviceContext: deviceContext
                )
            else {
                return result
            }

            var nextResult = result ?? [:]
            nextResult[header.key] = value
            return nextResult
        }

        return FetchKey(request: request, generation: refreshGeneration)
    }

    private var layers: [Layer] {
        dataSource.children.compactMap { $0 as? Layer }
    }

    @ViewBuilder
    private var redactedView: some View {
        ForEach(layers) {
            LayerView(layer: $0)
        }
        .redacted(reason: .placeholder)
    }

    /// UIKit takes a screen in an unselected tab, or covered by a push, out of the window. A sheet
    /// over it or the app in the background does not, so those keep polling. A data source with no
    /// screen, outside an Experience, counts as on screen.
    private static func isOnScreen(_ holder: ScreenViewControllerHolder?) -> Bool {
        guard let holder else {
            return true
        }

        return holder.screenViewController?.viewIfLoaded?.window != nil
    }
}

struct FetchKey: Equatable {
    var request: URLRequest
    var generation: Int

    // `URLRequest` equality ignores `httpBody`, so a body interpolated from parent data would
    // otherwise keep polling with its first value.
    static func == (lhs: FetchKey, rhs: FetchKey) -> Bool {
        lhs.request == rhs.request && lhs.request.httpBody == rhs.request.httpBody
            && lhs.generation == rhs.generation
    }
}

/// Runs one fetch loop per key, on the main actor, restarting it only when the key changes.
///
/// The loop holds this object only while storing a result, never during a fetch or a sleep, so a
/// view that leaves the hierarchy releases it and `deinit` cancels the loop, a request in flight
/// included.
///
/// Polls are skipped while `isOnScreen` is false, checked at each tick rather than on disappear,
/// since a data source showing nothing has no view to disappear. The first fetch always runs.
@MainActor
final class DataSourceLoop: ObservableObject {
    @Published private(set) var fetchedData: Any??

    private var key: FetchKey?
    private var task: Task<Void, Never>?

    /// Fetches, then refetches every `pollInterval` seconds. Each poll waits for the previous fetch
    /// to finish, so fetches never overlap.
    func run(
        _ key: FetchKey?,
        authContext: AuthenticationContext,
        authorizers: Authorizers,
        pollInterval: Int?,
        isOnScreen: @escaping @MainActor () -> Bool
    ) {
        guard task == nil || key != self.key else {
            return
        }

        task?.cancel()
        self.key = key
        guard let key else {
            task = nil
            return
        }

        task = Task { [weak self] in
            repeat {
                // Fetched into a local, not as `self?.store(await ...)`, which would hold `self`
                // for the whole request.
                let fetched = await Self.fetch(key, authContext: authContext, authorizers: authorizers)
                self?.store(fetched)
            } while await Self.waitForNextPoll(pollInterval, isOnScreen: isOnScreen) && self != nil
        }
    }

    private func store(_ fetched: Fetched?) {
        guard let fetched, !Task.isCancelled else {
            return
        }

        fetchedData = fetched.value
    }

    /// Waits a whole interval, and more while off screen, so a screen that comes back fetches at the
    /// next tick, up to one interval later. Returns false when the data source does not poll, or the
    /// loop was cancelled while waiting.
    private static func waitForNextPoll(_ pollInterval: Int?, isOnScreen: () -> Bool) async -> Bool {
        guard let pollInterval else {
            return false
        }

        repeat {
            // At least a second, so a zero or negative interval cannot refetch a failing endpoint
            // back to back.
            guard (try? await Task.sleep(for: .seconds(max(pollInterval, 1)))) != nil else {
                return false
            }
        } while !isOnScreen()

        return true
    }

    private struct Fetched {
        var value: Any?
    }

    /// Checks for cancellation between stages, so a view that has gone or changed request does not
    /// go on to run authorizers or send a request it no longer wants.
    private static func fetch(
        _ key: FetchKey,
        authContext: AuthenticationContext,
        authorizers: Authorizers
    ) async -> Fetched? {
        guard !Task.isCancelled else {
            return nil
        }

        var request = await authContext.authenticateRequest(request: key.request)
        guard !Task.isCancelled else {
            return nil
        }

        await authorizers.authorize(&request)
        guard !Task.isCancelled else {
            return nil
        }

        guard case .success(let value) = await URLSession.shared.fetchJSON(for: request) else {
            return nil
        }

        return Fetched(value: value)
    }

    deinit {
        task?.cancel()
    }
}
