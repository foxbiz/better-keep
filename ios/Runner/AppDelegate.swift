import Flutter
import GoogleSignIn
import UIKit
import BackgroundTasks
import UserNotifications
import alarm
import flutter_local_notifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var storageChannel: FlutterMethodChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Set up notification center delegate for alarm notifications
    if #available(iOS 10.0, *) {
      UNUserNotificationCenter.current().delegate = self as UNUserNotificationCenterDelegate
    }
    
    // Register background tasks for alarm plugin
    SwiftAlarmPlugin.registerBackgroundTasks()
    
    // Register background task for sync
    if #available(iOS 13.0, *) {
      BGTaskScheduler.shared.register(forTaskWithIdentifier: Bundle.main.bundleIdentifier! + ".sync", using: nil) { task in
        self.handleBackgroundSync(task: task as! BGProcessingTask)
      }
    }
    
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    FlutterLocalNotificationsPlugin.setPluginRegistrantCallback { registry in
      GeneratedPluginRegistrant.register(with: registry)
    }
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "ImageShareInbox") {
      let channel = FlutterMethodChannel(name: "com.betterkeep/image_shares", binaryMessenger: registrar.messenger())
      channel.setMethodCallHandler { call, result in
        do {
          switch call.method {
          case "pending":
            result(try ImageShareInbox.pending())
          case "owner":
            guard let owner = call.arguments as? [String: Any], let library = owner["library"] as? String else {
              result(FlutterError(code: "invalid_share", message: "Missing library", details: nil))
              return
            }
            try ImageShareInbox.setOwner(
              ImageShareOwner(library: library, account: owner["account"] as? String))
            result(nil)
          case "seal":
            try ImageShareInbox.seal()
            result(nil)
          case "unowned":
            result(try ImageShareInbox.unowned())
          case "adopt":
            try ImageShareInbox.adopt(call.arguments as? [String] ?? [])
            result(nil)
          case "complete", "failed":
            guard let id = call.arguments as? String else {
              result(FlutterError(code: "invalid_share", message: "Missing share ID", details: nil))
              return
            }
            if call.method == "failed" {
              result(try ImageShareInbox.failed(id))
            } else {
              try ImageShareInbox.complete(id)
              result(nil)
            }
          default:
            result(FlutterMethodNotImplemented)
          }
        } catch ImageShareError.unavailable {
          result(FlutterError(code: "image_share_unavailable", message: "Image share container is unavailable", details: nil))
        } catch {
          result(FlutterError(code: "image_share_failed", message: error.localizedDescription, details: nil))
        }
      }
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "StorageHealth") {
      let channel = FlutterMethodChannel(
        name: "com.betterkeep/storage", binaryMessenger: registrar.messenger())
      storageChannel = channel
      channel.setMethodCallHandler { call, result in
        guard call.method == "getAvailableBytes" else {
          result(FlutterMethodNotImplemented)
          return
        }
        guard let path = call.arguments as? String else {
          result(FlutterError(code: "storage_unavailable", message: "Missing data path", details: nil))
          return
        }
        do {
          let values = try URL(fileURLWithPath: path).resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey])
          result(values.volumeAvailableCapacityForImportantUsage)
        } catch {
          result(FlutterError(code: "storage_unavailable", message: "Storage information is unavailable", details: nil))
        }
      }
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "BetterKeepStorageGoogle") {
      let channel = FlutterMethodChannel(name: "com.betterkeep/storage_google", binaryMessenger: registrar.messenger())
    channel.setMethodCallHandler { call, result in
      let signIn = GIDSignIn.sharedInstance
      if call.method == "clientId" {
        result(signIn.configuration?.clientID)
        return
      }
      guard call.method == "grant" else { result(FlutterMethodNotImplemented); return }
      guard let user = signIn.currentUser else {
        result(FlutterError(code: "consent_required", message: "Authorize Google Drive again", details: nil)); return
      }
      user.refreshTokensIfNeeded { refreshed, error in
        guard error == nil, let refreshed = refreshed,
          let expiry = refreshed.accessToken.expirationDate else {
          result(FlutterError(code: "consent_required", message: "Authorize Google Drive again", details: nil)); return
        }
        result([
          "clientId": refreshed.configuration.clientID,
          "accessToken": refreshed.accessToken.tokenString,
          "refreshToken": refreshed.refreshToken.tokenString,
          "expiresAt": Int64(expiry.timeIntervalSince1970 * 1000)
        ])
      }
    }
    }

  }

  @available(iOS 13.0, *)
  func scheduleBackgroundSync() {
    let request = BGProcessingTaskRequest(identifier: Bundle.main.bundleIdentifier! + ".sync")
    request.requiresNetworkConnectivity = true
    request.requiresExternalPower = false
    
    do {
      try BGTaskScheduler.shared.submit(request)
    } catch {
      print("Could not schedule background sync: \(error)")
    }
  }
  
  @available(iOS 13.0, *)
  func handleBackgroundSync(task: BGProcessingTask) {
    // Schedule the next background sync
    scheduleBackgroundSync()
    
    // Create a background task assertion to keep the app running
    var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    backgroundTaskID = UIApplication.shared.beginBackgroundTask {
      UIApplication.shared.endBackgroundTask(backgroundTaskID)
    }
    
    task.expirationHandler = {
      UIApplication.shared.endBackgroundTask(backgroundTaskID)
    }
    
    // Mark task as complete after a reasonable time
    // The actual sync is handled by Flutter/Dart code
    DispatchQueue.main.asyncAfter(deadline: .now() + 25) {
      task.setTaskCompleted(success: true)
      UIApplication.shared.endBackgroundTask(backgroundTaskID)
    }
  }
  
  // Forward notification presentation to alarm plugin for proper handling
  override func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
    // Show notification even when app is in foreground
    if #available(iOS 14.0, *) {
      completionHandler([.banner, .sound, .badge])
    } else {
      completionHandler([.alert, .sound, .badge])
    }
  }
  
  // Forward notification response (including action button taps) to alarm plugin
  override func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
    // Let the parent class (and alarm plugin) handle all notification responses
    // The alarm plugin handles the stop button action internally
    // For dismiss and default actions, the alarm will continue ringing until user interacts with the app
    super.userNotificationCenter(center, didReceive: response, withCompletionHandler: completionHandler)
  }
}
