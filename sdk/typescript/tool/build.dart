import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';

import '../../../tool/compile_js.dart';

/// Generate the npm entry points and declarations from the Dart interop
/// signatures. Unsupported signatures fail the build.
Future<void> main() async {
  final root = File.fromUri(Platform.script).parent.parent;
  final lib = Directory('${root.path}/lib');
  final units = [
    for (final file
        in lib
            .listSync()
            .whereType<File>()
            .where((file) => file.path.endsWith('.dart'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path)))
      parseString(content: file.readAsStringSync(), path: file.path).unit,
  ];
  final declarations = StringBuffer('// Generated from lib/*.dart.\n\n');
  final exports = StringBuffer('const api = runtime.__livefireModule;\n');
  for (final declaration in units.expand((unit) => unit.declarations)) {
    switch (declaration) {
      case ClassDeclaration declaration
          when declaration.metadata.any((a) => a.name.name == 'JSExport'):
        final name = declaration.namePart.typeName.lexeme;
        final methods = _methods(declaration.body);
        if (name == '_Module') {
          for (final method in methods) {
            _export(method, declarations, exports);
          }
        } else if (!name.startsWith('_')) {
          _interface(declarations, name, methods);
        }
      case ExtensionTypeDeclaration declaration:
        _extension(declarations, declaration);
    }
  }

  await compileJsModule(
    root,
    'lib/api.dart',
    'index.js',
    exports: exports.toString(),
  );
  final build = Directory('${root.path}/build');
  await File('${build.path}/index.d.ts').writeAsString(declarations.toString());
  await File(
    '${build.path}/admin.js',
  ).writeAsString('export { admin } from "./index.js";\n');
  await File('${build.path}/admin.d.ts').writeAsString('''
export { admin } from "./index.js";
export type { AdminApi, AdminRoom, CreateRoomOptions, MintedToken, RoomListing, RoomPage } from "./index.js";
''');
}

Iterable<ClassMember> _members(ClassBody body) =>
    body is BlockClassBody ? body.members : const [];

Iterable<MethodDeclaration> _methods(ClassBody body) => _members(body)
    .whereType<MethodDeclaration>()
    .where((method) => !method.name.lexeme.startsWith('_') && !method.isStatic);

void _extension(StringBuffer out, ExtensionTypeDeclaration declaration) {
  final name = declaration.primaryConstructor.typeName.lexeme;
  final methods = _methods(declaration.body).toList();
  final parents =
      declaration.implementsClause?.interfaces ?? const <NamedType>[];
  final union = declaration.metadata
      .where((annotation) => annotation.name.name == '_Union')
      .singleOrNull;
  final constants = _members(
    declaration.body,
  ).whereType<FieldDeclaration>().expand((field) => field.fields.variables);
  if (union != null) {
    final variants = union.arguments!.arguments.single as ListLiteral;
    out.writeln('export type $name = ${variants.elements.join(' | ')};\n');
  } else if (parents.any((type) => type.name.lexeme == 'JSFunction')) {
    final call = methods.single;
    out.writeln(
      'export type $name = (${_parameters(call, skip: 1)}) => '
      '${_type(call.returnType)};\n',
    );
  } else if (parents.any((type) => type.name.lexeme == 'JSString')) {
    final literals = constants
        .map((variable) => variable.initializer!.toSource())
        .join(' | ');
    out.writeln('export type $name = $literals;\n');
  } else if (methods.isNotEmpty || !name.endsWith('Ref')) {
    final inherited = parents
        .map((type) => type.name.lexeme)
        .where((name) => name != 'JSObject' && name != 'JSAny');
    _interface(
      out,
      _ref(name),
      methods,
      optionalProperties: true,
      parents: inherited,
      jsonObject: name == 'GameState',
      constants: constants,
      stringUnion: name == 'RoomId',
    );
  }
}

void _interface(
  StringBuffer out,
  String name,
  Iterable<MethodDeclaration> methods, {
  bool optionalProperties = false,
  Iterable<String> parents = const [],
  bool jsonObject = false,
  Iterable<VariableDeclaration> constants = const [],
  bool stringUnion = false,
}) {
  final inherited = parents.isEmpty ? '' : ' extends ${parents.join(', ')}';
  if (stringUnion) {
    out.writeln('export type $name = string | {');
  } else {
    out.writeln('export interface $name$inherited {');
  }
  if (jsonObject) out.writeln('  [key: string]: unknown;');
  for (final field in constants) {
    out.writeln('  ${field.name.lexeme}: ${field.initializer!.toSource()};');
  }
  for (final method in methods) {
    final name = method.name.lexeme;
    final type = method.returnType;
    _doc(out, method.documentationComment, indent: '  ');
    if (method.isGetter) {
      final optional = optionalProperties && type?.question != null;
      out.writeln(
        '  ${optionalProperties ? '' : 'readonly '}$name'
        '${optional ? '?' : ''}: ${_type(type, optional: optional)};',
      );
    } else {
      out.writeln('  $name(${_parameters(method)}): ${_type(type)};');
    }
  }
  out.writeln('${stringUnion ? '};' : '}'}\n');
}

void _export(
  MethodDeclaration method,
  StringBuffer declarations,
  StringBuffer exports,
) {
  final name = method.name.lexeme;
  final type = _type(method.returnType);
  _doc(declarations, method.documentationComment);
  if (name == 'newSnapshotDecoder') {
    declarations.writeln('export const SnapshotDecoder: { new (): $type };');
    exports.writeln('''
export class SnapshotDecoder {
  constructor() {
    return Object.setPrototypeOf(api.newSnapshotDecoder(), new.target.prototype);
  }
}''');
  } else if (method.isGetter) {
    declarations.writeln('export const $name: $type;');
    exports.writeln('export const $name = api.$name;');
  } else {
    declarations.writeln(
      'export function $name(${_parameters(method)}): $type;',
    );
    exports.writeln('export const $name = api.$name.bind(api);');
  }
}

String _parameters(MethodDeclaration method, {int skip = 0}) => method
    .parameters!
    .parameters
    .skip(skip)
    .map((parameter) {
      final value = parameter is DefaultFormalParameter
          ? parameter.parameter
          : parameter;
      if (value is! SimpleFormalParameter || parameter.isNamed) {
        throw UnsupportedError('Unsupported JavaScript parameter: $parameter');
      }
      return '${value.name!.lexeme}${parameter.isOptional ? '?' : ''}: '
          '${_type(value.type, optional: parameter.isOptional)}';
    })
    .join(', ');

String _ref(String name) =>
    name.endsWith('Ref') ? name.substring(0, name.length - 3) : name;

String _type(TypeAnnotation? type, {bool optional = false}) {
  if (type is! NamedType)
    throw UnsupportedError('Unsupported JavaScript type: $type');
  final arguments = type.typeArguments?.arguments;
  final name = type.name.lexeme;
  final core = switch (name) {
    'String' || 'JSString' => 'string',
    'int' || 'double' || 'JSNumber' => 'number',
    'bool' || 'JSBoolean' => 'boolean',
    'JSAny' => 'unknown',
    '_NullableString' => 'string | null',
    'JSObject' => 'Record<string, unknown>',
    'JSArray' => 'Array<${_type(arguments!.single)}>',
    'JSPromise' =>
      'Promise<${arguments!.single.toSource() == 'JSAny?' ? 'void' : _type(arguments.single)}>',
    'JsonWebKey' || 'WebSocket' || 'void' => name,
    _ when type.importPrefix == null => _ref(name),
    _ => throw UnsupportedError('Unsupported interop type: $type'),
  };
  return !optional && type.question != null ? '$core | null' : core;
}

void _doc(StringBuffer out, Comment? doc, {String indent = ''}) {
  if (doc == null) return;
  out.writeln('$indent/**');
  for (final token in doc.tokens) {
    out.writeln('$indent *${token.lexeme.substring(3)}');
  }
  out.writeln('$indent */');
}
