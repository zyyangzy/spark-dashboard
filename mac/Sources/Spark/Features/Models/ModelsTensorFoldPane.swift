import SwiftUI

/// TensorFold：引擎镜像、部署、兼容的本地检查点、搜索兼容检查点
struct ModelsTensorFoldPane: View {
    @Bindable var store: ModelsStore
    var searchFocus: FocusState<Bool>.Binding? = nil

    var body: some View {
        if let st = store.tf, st.present != true {
            ModelsCallout(symbol: st.pulling == true ? "arrow.down.circle" : "shippingbox", tint: .accentColor,
                          title: st.pulling == true ? "Downloading TensorFold Engine" : "TensorFold Engine Not Downloaded",
                          message: st.pulling == true ? "Downloading the engine image… progress is shown in Downloads."
                                                      : "The engine image (the recipe author's prebuilt image, pinned by digest) is not downloaded yet.") {
                if st.pulling == true {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Download Engine") { store.prepareTF() }
                }
            }
        }

        ModelsDeploymentsSection(store: store, rows: store.tfDeployments, tensorFold: true,
                                 empty: store.vllmError.map { "Docker error: " + $0 } ?? "No TensorFold deployment",
                                 footer: "OpenAI-compatible API on port 8888 of the Spark (model `Qwen3.8-Flash-Next`). It appears in Open WebUI automatically via the model router. Only one TensorFold model can run at a time." + remoteNote)

        ModelsLocalSection(store: store, rows: store.tfLocal, tensorFold: true, title: "Downloaded Checkpoints",
                           empty: "No compatible checkpoint downloaded yet — see below")

        ModelsHFDiscover(store: store, engine: .tensorfold, searchFocus: searchFocus)
    }

    private var remoteNote: String {
        let names = store.servers.filter(\.cannotRunTensorFold).map(\.name)
        return names.isEmpty ? "" : "\nTensorFold needs a GB10/N1X (aarch64) GPU and Docker, so it can't run on: \(names.joined(separator: ", "))."
    }
}
