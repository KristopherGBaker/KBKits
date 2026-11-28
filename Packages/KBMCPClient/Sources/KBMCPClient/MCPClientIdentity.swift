import Foundation

/// Who the app is to the servers it connects to and to their authorization servers. The module carries no app's name: every
/// value here is the app's, passed where a client (`MCPClient`) and its sign-in (`MCPAuthorization`) are built.
public struct MCPClientIdentity: Sendable, Equatable {
    /// `clientInfo.name` in `initialize`.
    public var clientInfoName: String
    /// `clientInfo.version` in `initialize`.
    public var clientInfoVersion: String
    /// The app's Client ID Metadata Document URL: the `client_id` a sign-in sends to an authorization server that supports
    /// them. The app hosts the document there (`MCPClientMetadataDocument.json(for:)` renders it).
    public var clientIDMetadataDocumentURL: String
    /// The document's `client_name`.
    public var metadataDocumentClientName: String
    /// The `client_name` of a dynamic client registration (RFC 7591).
    public var registrationClientName: String
    /// The app's name as people read it: in the OAuth messages and on the page the browser shows after sign-in.
    public var displayName: String

    public init(
        clientInfoName: String, clientInfoVersion: String, clientIDMetadataDocumentURL: String, metadataDocumentClientName: String,
        registrationClientName: String, displayName: String
    ) {
        self.clientInfoName = clientInfoName
        self.clientInfoVersion = clientInfoVersion
        self.clientIDMetadataDocumentURL = clientIDMetadataDocumentURL
        self.metadataDocumentClientName = metadataDocumentClientName
        self.registrationClientName = registrationClientName
        self.displayName = displayName
    }

    /// One name for `clientInfo`, both client names and the display name: what most apps want.
    public init(name: String, version: String, clientIDMetadataDocumentURL: String) {
        self.init(
            clientInfoName: name, clientInfoVersion: version, clientIDMetadataDocumentURL: clientIDMetadataDocumentURL,
            metadataDocumentClientName: name, registrationClientName: name, displayName: name
        )
    }
}
