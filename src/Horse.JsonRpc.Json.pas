unit Horse.JsonRpc.Json;

{$IF DEFINED(FPC)}{$MODE DELPHI}{$H+}{$ENDIF}

// ============================================================================
//  Horse.JsonRpc.Json
//  The one unit in horse-jsonrpc that knows which JSON library it talks to:
//  System.JSON on Delphi, fpjson on Free Pascal. Every other unit in the
//  package goes through the functions below, so the compiler split lives here
//  and nowhere else. Horse core does the same thing ad hoc inside
//  Horse.Exception.pas; this is that shim lifted into a reusable surface.
//
//  Ownership rules (identical on both libraries):
//    - JsonParse returns a tree the CALLER owns. Free the root, never a child.
//    - JsonObjectAdd and JsonArrayAdd TAKE ownership of the value passed in.
//    - JsonObjectFind, JsonObjectValue and JsonArrayItem return NON-owning
//      references into the parent. Never free them.
//    - JsonClone returns a new tree the caller owns.
//
//  Member lookup is exact (case-sensitive), as JSON-RPC 2.0 requires for the
//  envelope keys. Case-insensitive matching, where wanted (named parameters
//  against Pascal identifiers), is done by the caller over JsonObjectName.
// ============================================================================

interface

uses
{$IF DEFINED(FPC)}
  SysUtils,
  Classes,
  fpjson,
  jsonparser;
{$ELSE}
  System.SysUtils,
  System.Classes,
  System.JSON;
{$ENDIF}

type
  TJsonNode = {$IF DEFINED(FPC)}TJSONData{$ELSE}TJSONValue{$ENDIF};
  TJsonObjectNode = TJSONObject;
  TJsonArrayNode = TJSONArray;

  TJsonNodeKind = (jnkNull, jnkBoolean, jnkNumber, jnkString, jnkArray, jnkObject);

/// Parses AText. Returns nil when the text is not valid JSON (never raises).
function JsonParse(const AText: string): TJsonNode;
function JsonKind(const ANode: TJsonNode): TJsonNodeKind;
/// Compact-ish serialisation. fpjson emits a space after ':' and ','; both
/// outputs are valid JSON and parse back identically.
function JsonToText(const ANode: TJsonNode): string;
function JsonClone(const ANode: TJsonNode): TJsonNode;

// ── objects ───────────────────────────────────────────────────────────────
function JsonObjectCount(const AObject: TJsonObjectNode): Integer;
function JsonObjectName(const AObject: TJsonObjectNode; const AIndex: Integer): string;
function JsonObjectValue(const AObject: TJsonObjectNode; const AIndex: Integer): TJsonNode;
/// Exact-name lookup; nil when absent.
function JsonObjectFind(const AObject: TJsonObjectNode; const AName: string): TJsonNode;
/// Takes ownership of AValue.
procedure JsonObjectAdd(const AObject: TJsonObjectNode; const AName: string; const AValue: TJsonNode);

// ── arrays ────────────────────────────────────────────────────────────────
function JsonArrayCount(const AArray: TJsonArrayNode): Integer;
function JsonArrayItem(const AArray: TJsonArrayNode; const AIndex: Integer): TJsonNode;
/// Takes ownership of AValue.
procedure JsonArrayAdd(const AArray: TJsonArrayNode; const AValue: TJsonNode);

// ── scalars ───────────────────────────────────────────────────────────────
function JsonAsString(const ANode: TJsonNode): string;
function JsonAsInt64(const ANode: TJsonNode): Int64;
function JsonAsDouble(const ANode: TJsonNode): Double;
function JsonAsBoolean(const ANode: TJsonNode): Boolean;
/// True for a number written without a fraction or exponent.
function JsonIsIntegral(const ANode: TJsonNode): Boolean;

// ── constructors (caller owns the result until it is added to a parent) ───
function JsonNewObject: TJsonObjectNode;
function JsonNewArray: TJsonArrayNode;
function JsonNewString(const AValue: string): TJsonNode;
function JsonNewInt64(const AValue: Int64): TJsonNode;
function JsonNewDouble(const AValue: Double): TJsonNode;
function JsonNewBoolean(const AValue: Boolean): TJsonNode;
function JsonNewNull: TJsonNode;

implementation

{$IF DEFINED(FPC)}

// ───────────────────────────── Free Pascal / fpjson ───────────────────────

function JsonParse(const AText: string): TJsonNode;
begin
  Result := nil;
  if Trim(AText) = '' then
    Exit;
  try
    Result := GetJSON(AText, True);
  except
    // EJSONParser and friends: any failure is "not JSON" to the caller.
    Result := nil;
  end;
end;

function JsonKind(const ANode: TJsonNode): TJsonNodeKind;
begin
  case ANode.JSONType of
    jtBoolean: Result := jnkBoolean;
    jtNumber:  Result := jnkNumber;
    jtString:  Result := jnkString;
    jtArray:   Result := jnkArray;
    jtObject:  Result := jnkObject;
  else
    Result := jnkNull;   // jtNull and jtUnknown
  end;
end;

function JsonToText(const ANode: TJsonNode): string;
begin
  Result := ANode.AsJSON;
end;

function JsonClone(const ANode: TJsonNode): TJsonNode;
begin
  Result := ANode.Clone;
end;

function JsonObjectCount(const AObject: TJsonObjectNode): Integer;
begin
  Result := AObject.Count;
end;

function JsonObjectName(const AObject: TJsonObjectNode; const AIndex: Integer): string;
begin
  Result := AObject.Names[AIndex];
end;

function JsonObjectValue(const AObject: TJsonObjectNode; const AIndex: Integer): TJsonNode;
begin
  Result := AObject.Items[AIndex];
end;

procedure JsonObjectAdd(const AObject: TJsonObjectNode; const AName: string; const AValue: TJsonNode);
begin
  AObject.Add(AName, AValue);
end;

function JsonArrayCount(const AArray: TJsonArrayNode): Integer;
begin
  Result := AArray.Count;
end;

function JsonArrayItem(const AArray: TJsonArrayNode; const AIndex: Integer): TJsonNode;
begin
  Result := AArray.Items[AIndex];
end;

procedure JsonArrayAdd(const AArray: TJsonArrayNode; const AValue: TJsonNode);
begin
  AArray.Add(AValue);
end;

function JsonAsString(const ANode: TJsonNode): string;
begin
  case ANode.JSONType of
    jtString, jtNumber, jtBoolean: Result := ANode.AsString;
  else
    Result := ANode.AsJSON;
  end;
end;

function JsonAsInt64(const ANode: TJsonNode): Int64;
begin
  Result := ANode.AsInt64;
end;

function JsonAsDouble(const ANode: TJsonNode): Double;
begin
  Result := ANode.AsFloat;
end;

function JsonAsBoolean(const ANode: TJsonNode): Boolean;
begin
  Result := ANode.AsBoolean;
end;

function JsonIsIntegral(const ANode: TJsonNode): Boolean;
begin
  Result := (ANode.JSONType = jtNumber) and
            (TJSONNumber(ANode).NumberType <> ntFloat);
end;

function JsonNewObject: TJsonObjectNode;
begin
  Result := TJSONObject.Create;
end;

function JsonNewArray: TJsonArrayNode;
begin
  Result := TJSONArray.Create;
end;

function JsonNewString(const AValue: string): TJsonNode;
begin
  Result := TJSONString.Create(AValue);
end;

function JsonNewInt64(const AValue: Int64): TJsonNode;
begin
  Result := TJSONInt64Number.Create(AValue);
end;

function JsonNewDouble(const AValue: Double): TJsonNode;
begin
  Result := TJSONFloatNumber.Create(AValue);
end;

function JsonNewBoolean(const AValue: Boolean): TJsonNode;
begin
  Result := TJSONBoolean.Create(AValue);
end;

function JsonNewNull: TJsonNode;
begin
  Result := TJSONNull.Create;
end;

{$ELSE}

// ───────────────────────────── Delphi / System.JSON ───────────────────────

function JsonParse(const AText: string): TJsonNode;
begin
  Result := nil;
  if Trim(AText) = '' then
    Exit;
  try
    // The one-argument overload returns nil on malformed input on every
    // Delphi since XE7; newer versions add a RaiseExc parameter that defaults
    // to False, so this call is the same on all of them.
    Result := TJSONObject.ParseJSONValue(AText);
  except
    Result := nil;
  end;
end;

function JsonKind(const ANode: TJsonNode): TJsonNodeKind;
begin
  // TJSONNumber descends from TJSONString in System.JSON: test it first.
  if ANode is TJSONNumber then
    Result := jnkNumber
  else if ANode is TJSONString then
    Result := jnkString
  else if (ANode is TJSONTrue) or (ANode is TJSONFalse) then
    Result := jnkBoolean
  else if ANode is TJSONArray then
    Result := jnkArray
  else if ANode is TJSONObject then
    Result := jnkObject
  else
    Result := jnkNull;
end;

function JsonToText(const ANode: TJsonNode): string;
begin
  Result := {$IF CompilerVersion > 27.0}ANode.ToJSON{$ELSE}ANode.ToString{$IFEND};
end;

function JsonClone(const ANode: TJsonNode): TJsonNode;
begin
  Result := TJSONValue(ANode.Clone);
end;

function JsonObjectCount(const AObject: TJsonObjectNode): Integer;
begin
  Result := AObject.Count;
end;

function JsonObjectName(const AObject: TJsonObjectNode; const AIndex: Integer): string;
begin
  Result := AObject.Pairs[AIndex].JsonString.Value;
end;

function JsonObjectValue(const AObject: TJsonObjectNode; const AIndex: Integer): TJsonNode;
begin
  Result := AObject.Pairs[AIndex].JsonValue;
end;

procedure JsonObjectAdd(const AObject: TJsonObjectNode; const AName: string; const AValue: TJsonNode);
begin
  AObject.AddPair(AName, AValue);
end;

function JsonArrayCount(const AArray: TJsonArrayNode): Integer;
begin
  Result := AArray.Count;
end;

function JsonArrayItem(const AArray: TJsonArrayNode; const AIndex: Integer): TJsonNode;
begin
  Result := AArray.Items[AIndex];
end;

procedure JsonArrayAdd(const AArray: TJsonArrayNode; const AValue: TJsonNode);
begin
  AArray.AddElement(AValue);
end;

function JsonAsString(const ANode: TJsonNode): string;
begin
  if ANode is TJSONString then          // covers TJSONNumber too
    Result := TJSONString(ANode).Value
  else if ANode is TJSONTrue then
    Result := 'true'
  else if ANode is TJSONFalse then
    Result := 'false'
  else
    Result := JsonToText(ANode);
end;

function JsonAsInt64(const ANode: TJsonNode): Int64;
begin
  Result := TJSONNumber(ANode).AsInt64;
end;

function JsonAsDouble(const ANode: TJsonNode): Double;
begin
  Result := TJSONNumber(ANode).AsDouble;
end;

function JsonAsBoolean(const ANode: TJsonNode): Boolean;
begin
  Result := ANode is TJSONTrue;
end;

function JsonIsIntegral(const ANode: TJsonNode): Boolean;
var
  LText: string;
begin
  Result := False;
  if not (ANode is TJSONNumber) then
    Exit;
  LText := TJSONNumber(ANode).Value;
  Result := (Pos('.', LText) = 0) and (Pos('e', LText) = 0) and (Pos('E', LText) = 0);
end;

function JsonNewObject: TJsonObjectNode;
begin
  Result := TJSONObject.Create;
end;

function JsonNewArray: TJsonArrayNode;
begin
  Result := TJSONArray.Create;
end;

function JsonNewString(const AValue: string): TJsonNode;
begin
  Result := TJSONString.Create(AValue);
end;

function JsonNewInt64(const AValue: Int64): TJsonNode;
begin
  Result := TJSONNumber.Create(AValue);
end;

function JsonNewDouble(const AValue: Double): TJsonNode;
begin
  Result := TJSONNumber.Create(AValue);
end;

function JsonNewBoolean(const AValue: Boolean): TJsonNode;
begin
  if AValue then
    Result := TJSONTrue.Create
  else
    Result := TJSONFalse.Create;
end;

function JsonNewNull: TJsonNode;
begin
  Result := TJSONNull.Create;
end;

{$ENDIF}

// ───────────────────────────── shared ─────────────────────────────────────

function JsonObjectFind(const AObject: TJsonObjectNode; const AName: string): TJsonNode;
var
  I: Integer;
begin
  // Own loop on both compilers so the match is exact and identical: fpjson's
  // Find and System.JSON's GetValue differ in corner cases, and the JSON-RPC
  // envelope keys must be matched byte-for-byte.
  Result := nil;
  for I := 0 to JsonObjectCount(AObject) - 1 do
    if JsonObjectName(AObject, I) = AName then
    begin
      Result := JsonObjectValue(AObject, I);
      Exit;
    end;
end;

end.
