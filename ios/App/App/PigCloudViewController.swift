import UIKit
import Capacitor

class PigCloudViewController: CAPBridgeViewController {

    override open func instanceDescriptor() -> InstanceDescriptor {
        let descriptor = super.instanceDescriptor()
        descriptor.handleApplicationNotifications = false
        return descriptor
    }

    override open func capacitorDidLoad() {
        bridge?.registerPluginInstance(MediaSaverPlugin())
        bridge?.registerPluginInstance(PushPlugin())
        bridge?.registerPluginInstance(KeyVaultPlugin())
        bridge?.registerPluginInstance(AppIconPlugin())
        bridge?.registerPluginInstance(ThemePlugin())
        #if PIGCLOUD_CAMERA_ROLL
        bridge?.registerPluginInstance(CameraRollPlugin())
        #endif
    }
}
