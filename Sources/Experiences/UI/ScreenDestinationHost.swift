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

import SwiftUI

/// Lets the navigation stack that owns an experience's path register the destination for
/// experience screen pushes, instead of `RenderExperienceView` registering it from inside
/// the stack's root.
///
/// iOS 17 and 18 re-evaluate a `navigationDestination` declared below other destinations in
/// the root without end when an unrelated value is appended to the path, which hangs the main
/// thread until the watchdog kills the app.
package final class ScreenDestinationHost {
    private var makeScreenView: ((ScreenDestination) -> ScreenView)?

    package init() {}

    func attach(
        experience: ExperienceModel,
        urlParameters: [String: String],
        userInfo: [String: Any],
        authorizers: Authorizers,
        carouselState: CarouselState,
        experienceManager: ExperienceManager,
        path: Binding<NavigationPath>
    ) {
        makeScreenView = { destination in
            ScreenView(
                experience: experience,
                screen: destination.screen,
                data: destination.data,
                urlParameters: urlParameters,
                userInfo: userInfo,
                authorizers: authorizers,
                carouselState: carouselState,
                experienceManager: experienceManager,
                path: path
            )
        }
    }

    @ViewBuilder
    fileprivate func view(for destination: ScreenDestination) -> some View {
        if let makeScreenView {
            makeScreenView(destination)
        }
    }
}

extension View {
    package func experienceScreenDestinations(_ host: ScreenDestinationHost) -> some View {
        navigationDestination(for: ScreenDestination.self) { destination in
            host.view(for: destination)
        }
    }
}
