unit Horse.JsonRpc.WebSocket;

{$IF DEFINED(FPC)}{$MODE DELPHI}{$H+}{$ENDIF}

// ============================================================================
//  Horse.JsonRpc.WebSocket
//  Runs a THorseJsonRpcServer over a Horse WebSocket connection: every text
//  frame is one JSON-RPC payload (a call or a batch), every answer is one
//  text frame; notifications and notification-only batches produce no frame.
//
//  Usage (Delphi):
//    THorse.Get('/rpc-ws',
//      procedure(Req: THorseRequest; Res: THorseResponse)
//      begin
//        Res.UpgradeToWebSocket(
//          procedure(const AConn: IHorseWebSocketConnection)
//          begin
//            THorseJsonRpcWebSocket.Attach(AConn, LServer);
//          end);
//      end);
//
//  Usage (FPC): same, with a plain procedure as the OnConnect callback.
//
//  Attach sets the connection's OnMessage, and by default its OnDisconnect
//  too (to drop the binding). If you need your own OnDisconnect, pass
//  AOwnDisconnect = False and call Detach from your handler.
//
//  Which providers can upgrade: those that register a THorseWebSocketUpgrader
//  in Horse core — Indy, epoll, IOCP, the FPC daemon/LCL shapes, and nghttp2
//  (RFC 8441 over h2). CrossSocket, mORMot and ICS have no WebSocket today;
//  Res.UpgradeToWebSocket answers 501 there, before this unit is reached.
//
//  Binding table: the callback types are plain procedures on FPC, so the
//  server for a connection cannot be captured in a closure. A unit-level map
//  keyed by the connection's interface pointer does it on both compilers.
//  The map holds no reference to the connection (it must not keep it alive)
//  and is cleaned by OnDisconnect; a connection destroyed without that
//  callback leaves a stale key that the next connection at the same address
//  would inherit, which is why Attach always overwrites an existing key.
// ============================================================================

interface

uses
{$IF DEFINED(FPC)}
  SysUtils,
  SyncObjs,
  Generics.Collections,
{$ELSE}
  System.SysUtils,
  System.SyncObjs,
  System.Generics.Collections,
{$ENDIF}
  Horse.Core.WebSocket,
  Horse.JsonRpc;

type
  THorseJsonRpcWebSocket = class
  public
    /// Binds AConnection to AServer. Call from your OnConnect callback.
    class procedure Attach(const AConnection: IHorseWebSocketConnection; const AServer: THorseJsonRpcServer;
      const AOwnDisconnect: Boolean = True); static;
    /// Drops the binding. Automatic when AOwnDisconnect was True.
    class procedure Detach(const AConnection: IHorseWebSocketConnection); static;
    /// Number of live bindings (diagnostics).
    class function Count: Integer; static;
  end;

implementation

var
  GLock: TCriticalSection;
  GBindings: TDictionary<Pointer, THorseJsonRpcServer>;

function FindServer(const AConnection: IHorseWebSocketConnection): THorseJsonRpcServer;
begin
  GLock.Enter;
  try
    if not GBindings.TryGetValue(Pointer(AConnection), Result) then
      Result := nil;
  finally
    GLock.Leave;
  end;
end;

procedure JsonRpcWsOnMessage(const AConnection: IHorseWebSocketConnection; const AMessage: string);
var
  LServer: THorseJsonRpcServer;
  LResponse: string;
begin
  LServer := FindServer(AConnection);
  if LServer = nil then
    Exit;
  // Dispatch never raises for client input. SendText can, on a socket that
  // closed under us; the connection's own error path handles that, and a
  // handler exception must never escape onto a provider's I/O thread.
  try
    if LServer.Dispatch(AMessage, LResponse) then
      AConnection.SendText(LResponse);
  except
    on E: Exception do
      AConnection.TriggerError(E);
  end;
end;

procedure JsonRpcWsOnDisconnect(const AConnection: IHorseWebSocketConnection);
begin
  THorseJsonRpcWebSocket.Detach(AConnection);
end;

{ THorseJsonRpcWebSocket }

class procedure THorseJsonRpcWebSocket.Attach(const AConnection: IHorseWebSocketConnection;
  const AServer: THorseJsonRpcServer; const AOwnDisconnect: Boolean);
begin
  if AConnection = nil then
    raise EHorseJsonRpcRegistry.Create('THorseJsonRpcWebSocket.Attach: connection is nil');
  if AServer = nil then
    raise EHorseJsonRpcRegistry.Create('THorseJsonRpcWebSocket.Attach: server is nil');
  GLock.Enter;
  try
    GBindings.AddOrSetValue(Pointer(AConnection), AServer);
  finally
    GLock.Leave;
  end;
  AConnection.OnMessage := JsonRpcWsOnMessage;
  if AOwnDisconnect then
    AConnection.OnDisconnect := JsonRpcWsOnDisconnect;
end;

class procedure THorseJsonRpcWebSocket.Detach(const AConnection: IHorseWebSocketConnection);
begin
  if AConnection = nil then
    Exit;
  GLock.Enter;
  try
    GBindings.Remove(Pointer(AConnection));
  finally
    GLock.Leave;
  end;
end;

class function THorseJsonRpcWebSocket.Count: Integer;
begin
  GLock.Enter;
  try
    Result := GBindings.Count;
  finally
    GLock.Leave;
  end;
end;

initialization
  GLock := TCriticalSection.Create;
  GBindings := TDictionary<Pointer, THorseJsonRpcServer>.Create;

finalization
  GBindings.Free;
  GLock.Free;

end.
