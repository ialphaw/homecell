import Contacts
import ContactsUI
import SwiftUI

struct AppleContactEditor: UIViewControllerRepresentable {
    @Environment(\.dismiss) private var dismiss
    let identifier: String?

    init(identifier: String?) { self.identifier = identifier }

    func makeCoordinator() -> Coordinator { Coordinator(dismiss: dismiss) }

    func makeUIViewController(context: Context) -> UINavigationController {
        let root: UIViewController
        if let identifier {
            do {
                let contact = try CNContactStore().unifiedContact(
                    withIdentifier: identifier,
                    keysToFetch: [CNContactViewController.descriptorForRequiredKeys()]
                )
                let editor = CNContactViewController(for: contact)
                editor.allowsEditing = true
                editor.allowsActions = false
                editor.navigationItem.leftBarButtonItem = doneButton(for: context.coordinator)
                editor.delegate = context.coordinator
                root = editor
            } catch {
                let unavailable = UIHostingController(rootView: Text("This contact is no longer available.").padding())
                unavailable.navigationItem.title = String(localized: "Contacts")
                unavailable.navigationItem.rightBarButtonItem = doneButton(for: context.coordinator)
                root = unavailable
            }
        } else {
            let editor = CNContactViewController(forNewContact: nil)
            editor.delegate = context.coordinator
            root = editor
        }

        return UINavigationController(rootViewController: root)
    }

    func updateUIViewController(_ navigationController: UINavigationController, context: Context) {}

    private func doneButton(for coordinator: Coordinator) -> UIBarButtonItem {
        UIBarButtonItem(title: String(localized: "Done"), style: .done, target: coordinator, action: #selector(Coordinator.close))
    }

    final class Coordinator: NSObject, CNContactViewControllerDelegate {
        private let dismiss: DismissAction

        init(dismiss: DismissAction) { self.dismiss = dismiss }

        @objc func close() { dismiss() }

        func contactViewController(_ viewController: CNContactViewController, didCompleteWith contact: CNContact?) {
            close()
        }
    }
}
