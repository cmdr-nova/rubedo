package gleamgen

import (
	"bytes"
	"context"
	"fmt"
	"os/exec"
	"slices"
	"sort"
	"strconv"
	"strings"
)

// gleamWriter writes one generated Gleam module and records the modules it
// refers to, so it imports exactly those. The first schema the writer cannot
// express is kept in err, and the module is then discarded.
type gleamWriter struct {
	model    *gleamModel
	module   string
	values   bool
	out      strings.Builder
	imports  map[string]bool
	reserved map[string]bool
	err      error
}

func newWriter(model *gleamModel, module string, values bool) *gleamWriter {
	return &gleamWriter{model: model, module: module, values: values, imports: map[string]bool{}, reserved: model.reservedNames()}
}

// fail records the first error found while writing the module.
func (w *gleamWriter) fail(err error) {
	if w.err == nil {
		w.err = err
	}
}

func (w *gleamWriter) printf(format string, args ...any) {
	fmt.Fprintf(&w.out, format, args...)
}

// use records an import of a library module and returns its name.
func (w *gleamWriter) use(name string) string {
	w.imports[name] = true
	return name
}

// runtime records an import of the configured wire runtime module and returns
// its qualifier name.
func (w *gleamWriter) runtime() string {
	w.imports["runtime"] = true
	return w.model.cfg.WirePackage
}

// wire returns the qualifier for a wire module's members.
func (w *gleamWriter) wire(module string) string {
	if !w.values && module == w.module {
		return ""
	}
	w.imports["wire:"+module] = true
	return module + "."
}

func (w *gleamWriter) importLines() string {
	var lines []string
	for name := range w.imports {
		switch {
		case strings.HasPrefix(name, "wire:"):
			lines = append(lines, "import "+w.model.cfg.WirePackage+"/"+strings.TrimPrefix(name, "wire:"))
		case strings.HasPrefix(name, "values:"):
			module := strings.TrimPrefix(name, "values:")
			lines = append(lines, "import "+w.model.cfg.ValuesPackage+"/"+module+" as "+module+"_values")
		case name == "json":
			lines = append(lines, "import gleam/json")
		case name == "decode":
			lines = append(lines, "import gleam/dynamic/decode")
		case name == "option" || name == "dict" || name == "list" || name == "dynamic":
			lines = append(lines, "import gleam/"+name)
		case name == "qcheck":
			lines = append(lines, "import qcheck")
		case name == "runtime":
			lines = append(lines, "import "+w.model.cfg.WirePackage)
		case name == "gen":
			lines = append(lines, "import "+w.model.cfg.ValuesPackage+" as gen")
		default:
			panic("gleamgen: unknown import " + name)
		}
	}
	sort.Strings(lines)
	return strings.Join(lines, "\n")
}

// reservedNames holds the names a generated variable must not shadow.
func (m *gleamModel) reservedNames() map[string]bool {
	names := map[string]bool{
		"json": true, "decode": true, "option": true, "dict": true, "list": true, "dynamic": true,
		m.cfg.WirePackage: true, "qcheck": true, "gen": true, "value": true, "tag": true, "item": true,
	}
	for _, module := range m.moduleList {
		names[module] = true
		names[module+"_values"] = true
	}
	return names
}

func (w *gleamWriter) variable(label string) string {
	if w.reserved[label] {
		return label + "_"
	}
	return label
}

func gleamString(text string) string {
	var out strings.Builder
	out.WriteByte('"')
	for _, char := range text {
		switch char {
		case '"':
			out.WriteString(`\"`)
		case '\\':
			out.WriteString(`\\`)
		case '\n':
			out.WriteString(`\n`)
		case '\r':
			out.WriteString(`\r`)
		case '\t':
			out.WriteString(`\t`)
		default:
			if char < 0x20 || char == 0x7f {
				fmt.Fprintf(&out, `\u{%X}`, char)
			} else {
				out.WriteRune(char)
			}
		}
	}
	out.WriteByte('"')
	return out.String()
}

func gleamFloat(value float64) string {
	text := strconv.FormatFloat(value, 'f', -1, 64)
	if !strings.Contains(text, ".") {
		text += ".0"
	}
	return text
}

func (w *gleamWriter) someInt(value *int) string {
	w.use("option")
	if value == nil {
		return "option.None"
	}
	return "option.Some(" + strconv.Itoa(*value) + ")"
}

func (w *gleamWriter) someInt64(value *int64) string {
	w.use("option")
	if value == nil {
		return "option.None"
	}
	return "option.Some(" + strconv.FormatInt(*value, 10) + ")"
}

func (w *gleamWriter) someFloat(value *float64) string {
	w.use("option")
	if value == nil {
		return "option.None"
	}
	return "option.Some(" + gleamFloat(*value) + ")"
}

func (w *gleamWriter) typeExpr(built *gleamType) string {
	switch built.kind {
	case kindString:
		return "String"
	case kindInt:
		return "Int"
	case kindFloat:
		return "Float"
	case kindBool:
		return "Bool"
	case kindDynamic:
		return w.use("dynamic") + ".Dynamic"
	case kindNil:
		return "Nil"
	case kindNamed:
		return w.wire(built.decl.module) + built.decl.name
	case kindList:
		return "List(" + w.typeExpr(built.elem) + ")"
	case kindDict:
		return w.use("dict") + ".Dict(String, " + w.typeExpr(built.elem) + ")"
	case kindOption:
		return w.use("option") + ".Option(" + w.typeExpr(built.elem) + ")"
	case kindTuple:
		if built.rest == nil {
			return "#(" + w.typeExpr(built.prefix[0]) + ", " + w.typeExpr(built.prefix[1]) + ")"
		}
		return "#(" + w.typeExpr(built.prefix[0]) + ", List(" + w.typeExpr(built.rest) + "))"
	}
	panic("gleamgen: unknown type kind")
}

func (w *gleamWriter) fieldType(item *field) string {
	switch item.mode {
	case modeNullable, modeOptional:
		return w.use("option") + ".Option(" + w.typeExpr(item.inner) + ")"
	case modePatch:
		return w.runtime() + ".Patch(" + w.typeExpr(item.inner) + ")"
	case modeRequired:
	}
	return w.typeExpr(item.inner)
}

func (w *gleamWriter) encodeApply(built *gleamType, value string) string {
	switch built.kind {
	case kindString, kindInt, kindFloat, kindBool, kindDynamic, kindNamed, kindNil:
		return w.encodeFn(built) + "(" + value + ")"
	case kindList:
		return w.use("json") + ".array(" + value + ", " + w.encodeFn(built.elem) + ")"
	case kindDict:
		return w.runtime() + ".encode_dict(" + value + ", " + w.encodeFn(built.elem) + ")"
	case kindOption:
		return w.use("json") + ".nullable(" + value + ", " + w.encodeFn(built.elem) + ")"
	case kindTuple:
		first := w.encodeApply(built.prefix[0], value+".0")
		if built.rest == nil {
			return w.use("json") + ".preprocessed_array([" + first + ", " + w.encodeApply(built.prefix[1], value+".1") + "])"
		}
		return w.use("json") + ".preprocessed_array([" + first + ", .." + w.use("list") + ".map(" + value + ".1, " + w.encodeFn(built.rest) + ")])"
	}
	panic("gleamgen: unknown type kind")
}

func (w *gleamWriter) encodeFn(built *gleamType) string {
	switch built.kind {
	case kindString:
		return w.use("json") + ".string"
	case kindInt:
		return w.use("json") + ".int"
	case kindFloat:
		return w.use("json") + ".float"
	case kindBool:
		return w.use("json") + ".bool"
	case kindDynamic:
		return w.runtime() + ".encode_dynamic"
	case kindNil:
		return w.runtime() + ".encode_null"
	case kindNamed:
		return w.wire(built.decl.module) + "encode_" + snakeName(built.decl.name)
	case kindList, kindDict, kindTuple, kindOption:
	}
	return "fn(item) { " + w.encodeApply(built, "item") + " }"
}

func (w *gleamWriter) decoder(built *gleamType) string {
	b := built.bounds
	switch built.kind {
	case kindString:
		return w.textDecoder(b)
	case kindInt:
		if b.minimum == nil && b.maximum == nil {
			return w.use("decode") + ".int"
		}
		return fmt.Sprintf("%s.integer(minimum: %s, maximum: %s)", w.runtime(), w.someInt64(b.minimum), w.someInt64(b.maximum))
	case kindFloat:
		return fmt.Sprintf("%s.number(minimum: %s, maximum: %s)", w.runtime(), w.someFloat(b.minFloat), w.someFloat(b.maxFloat))
	case kindBool:
		return w.use("decode") + ".bool"
	case kindDynamic:
		return w.use("decode") + ".dynamic"
	case kindNil:
		return w.runtime() + ".null()"
	case kindNamed:
		return w.wire(built.decl.module) + snakeName(built.decl.name) + "_decoder()"
	case kindList:
		return w.listDecoder(built)
	case kindDict:
		if b.maxProps == nil {
			return w.use("decode") + ".dict(decode.string, " + w.decoder(built.elem) + ")"
		}
		return fmt.Sprintf("%s.dict_of(%s, max_properties: %s)", w.runtime(), w.decoder(built.elem), w.someInt(b.maxProps))
	case kindOption:
		return w.use("decode") + ".optional(" + w.decoder(built.elem) + ")"
	case kindTuple:
		return w.tupleDecoder(built)
	}
	panic("gleamgen: unknown type kind")
}

func (w *gleamWriter) textDecoder(b bounds) string {
	if b.minLength == 0 && b.maxLength == nil && b.minBytes == 0 && b.maxBytes == nil {
		return w.use("decode") + ".string"
	}
	if b.minLength == 0 && b.minBytes == 0 && b.maxBytes == nil {
		return fmt.Sprintf("%s.text_max(%d)", w.runtime(), *b.maxLength)
	}
	return fmt.Sprintf("%s.text(min_length: %d, max_length: %s, min_bytes: %d, max_bytes: %s)",
		w.runtime(), b.minLength, w.someInt(b.maxLength), b.minBytes, w.someInt(b.maxBytes))
}

func (w *gleamWriter) listDecoder(built *gleamType) string {
	b := built.bounds
	if b.minItems == 0 && b.maxItems == nil {
		return w.use("decode") + ".list(" + w.decoder(built.elem) + ")"
	}
	if b.minItems == 0 {
		return fmt.Sprintf("%s.list_max(%s, %d)", w.runtime(), w.decoder(built.elem), *b.maxItems)
	}
	return fmt.Sprintf("%s.list_of(%s, min_items: %d, max_items: %s)", w.runtime(), w.decoder(built.elem), b.minItems, w.someInt(b.maxItems))
}

func (w *gleamWriter) tupleDecoder(built *gleamType) string {
	if built.rest == nil {
		return fmt.Sprintf("%s.pair(%s, %s)", w.runtime(), w.decoder(built.prefix[0]), w.decoder(built.prefix[1]))
	}
	var limit *int
	if built.bounds.maxItems != nil {
		rest := *built.bounds.maxItems - 1
		limit = &rest
	}
	return fmt.Sprintf("%s.head_and_rest(%s, %s, max_rest: %s)", w.runtime(), w.decoder(built.prefix[0]), w.decoder(built.rest), w.someInt(limit))
}

func (w *gleamWriter) constJSON(value any) string {
	switch constant := value.(type) {
	case string:
		return w.use("json") + ".string(" + gleamString(constant) + ")"
	case int:
		return w.use("json") + ".int(" + strconv.Itoa(constant) + ")"
	case bool:
		return w.use("json") + ".bool(" + strconv.FormatBool(constant) + ")"
	case nil:
		return w.use("json") + ".null()"
	}
	w.fail(fmt.Errorf("gleamgen: unsupported constant %v (%T)", value, value))
	return ""
}

func (w *gleamWriter) constDecoder(value any) string {
	switch constant := value.(type) {
	case string:
		return w.runtime() + ".constant_string(" + gleamString(constant) + ")"
	case int:
		return w.runtime() + ".constant_int(" + strconv.Itoa(constant) + ")"
	case nil:
		return w.runtime() + ".null()"
	}
	w.fail(fmt.Errorf("gleamgen: a decoder cannot check the constant %v (%T)", value, value))
	return ""
}

// recordEncoder writes a record's JSON object, reading each field with
// access.
func (w *gleamWriter) recordEncoder(built *record, access func(*field) string) string {
	wire := w.runtime()
	var entries []string
	for _, item := range built.entries {
		key := gleamString(item.key)
		if item.field == nil {
			entries = append(entries, wire+".required("+key+", "+w.constJSON(item.constant)+")")
			continue
		}
		value := access(item.field)
		inner := item.field.inner
		switch item.field.mode {
		case modeRequired:
			entries = append(entries, wire+".required("+key+", "+w.encodeApply(inner, value)+")")
		case modeNullable:
			entries = append(entries, wire+".required("+key+", "+w.use("json")+".nullable("+value+", "+w.encodeFn(inner)+"))")
		case modeOptional:
			entries = append(entries, wire+".optional("+key+", "+value+", "+w.encodeFn(inner)+")")
		case modePatch:
			entries = append(entries, wire+".patch("+key+", "+value+", "+w.encodeFn(inner)+")")
		}
	}
	return wire + ".object([" + strings.Join(entries, ", ") + "])"
}

func (w *gleamWriter) recordDecoder(built *record, ctor string) string {
	var lines, args, keys []string
	hasFields := false
	for _, item := range built.entries {
		key := gleamString(item.key)
		keys = append(keys, key)
		if item.field == nil {
			constant := w.constDecoder(item.constant)
			if item.required {
				lines = append(lines, "use _ <- "+w.use("decode")+".field("+key+", "+constant+")")
			} else {
				lines = append(lines, "use _ <- "+w.use("decode")+".optional_field("+key+", Nil, "+constant+")")
			}
			continue
		}
		hasFields = true
		name := w.variable(item.field.label)
		inner := w.decoder(item.field.inner)
		decode := w.use("decode")
		switch item.field.mode {
		case modeRequired:
			lines = append(lines, "use "+name+" <- "+decode+".field("+key+", "+inner+")")
		case modeNullable:
			lines = append(lines, "use "+name+" <- "+decode+".field("+key+", decode.optional("+inner+"))")
		case modeOptional:
			w.use("option")
			if item.field.nullable {
				lines = append(lines, "use "+name+" <- "+decode+".optional_field("+key+", option.None, decode.optional("+inner+"))")
			} else {
				lines = append(lines, "use "+name+" <- "+decode+".optional_field("+key+", option.None, decode.map("+inner+", option.Some))")
			}
		case modePatch:
			wire := w.runtime()
			lines = append(lines, "use "+name+" <- "+decode+".optional_field("+key+", "+wire+".Keep, "+wire+".patch_decoder("+inner+"))")
		}
		args = append(args, item.field.label+": "+name)
	}
	success := w.use("decode") + ".success(" + ctor + ")"
	if len(args) > 0 {
		success = w.use("decode") + ".success(" + ctor + "(" + strings.Join(args, ", ") + "))"
	}
	body := success
	if len(lines) > 0 {
		body = "{\n" + strings.Join(lines, "\n") + "\n" + success + "\n}"
	}
	switch {
	case built.closed:
		return w.runtime() + ".closed([" + strings.Join(keys, ", ") + "], " + body + ")"
	case !hasFields:
		// An open object without properties still has to be an object.
		return w.use("decode") + ".then(" + w.use("decode") + ".dict(decode.string, " + w.use("decode") + ".dynamic), fn(_) { " + body + " })"
	}
	return body
}

func (w *gleamWriter) docComment(text string) {
	text = strings.TrimSpace(text)
	if text == "" {
		return
	}
	for line := range strings.SplitSeq(text, "\n") {
		w.printf("///%s\n", strings.TrimRight(" "+line, " "))
	}
}

func (w *gleamWriter) writeDecl(item *decl) {
	snake := snakeName(item.name)
	need := w.model.codecNeed(item)
	w.printf("\n")
	if item.component != "" {
		w.docComment(item.description)
		if item.description != "" {
			w.printf("///\n")
		}
		w.printf("/// The `%s` schema.\n", item.component)
	}
	switch item.kind {
	case declAlias:
		w.printf("pub type %s =\n  %s\n", item.name, w.typeExpr(item.alias))
		if need.encode {
			w.printf("\npub fn encode_%s(value: %s) -> %s.Json {\n%s\n}\n", snake, item.name, w.use("json"), w.encodeApply(item.alias, "value"))
		}
		if need.decode {
			w.printf("\npub fn %s_decoder() -> %s.Decoder(%s) {\n%s\n}\n", snake, w.use("decode"), item.name, w.decoder(item.alias))
		}
	case declRecord:
		w.writeRecord(item, snake, need)
	case declEnum:
		w.writeEnum(item, snake, need)
	case declUnion:
		w.writeUnion(item, snake, need)
	}
}

func (w *gleamWriter) recordFields(built *record) string {
	var fields []string
	for _, item := range built.entries {
		if item.field != nil {
			fields = append(fields, item.field.label+": "+w.fieldType(item.field))
		}
	}
	if len(fields) == 0 {
		return ""
	}
	return "(" + strings.Join(fields, ", ") + ")"
}

func hasFields(built *record) bool {
	return slices.ContainsFunc(built.entries, func(item entry) bool { return item.field != nil })
}

func (w *gleamWriter) writeRecord(item *decl, snake string, need codecNeed) {
	w.printf("pub type %s {\n  %s%s\n}\n", item.name, item.name, w.recordFields(item.record))
	if need.encode {
		parameter := "value"
		if !hasFields(item.record) {
			parameter = "_value"
		}
		encoded := w.recordEncoder(item.record, func(f *field) string { return "value." + f.label })
		w.printf("\npub fn encode_%s(%s: %s) -> %s.Json {\n%s\n}\n", snake, parameter, item.name, w.use("json"), encoded)
	}
	if need.decode {
		w.printf("\npub fn %s_decoder() -> %s.Decoder(%s) {\n%s\n}\n", snake, w.use("decode"), item.name, w.recordDecoder(item.record, item.name))
	}
}

func (w *gleamWriter) writeEnum(item *decl, snake string, need codecNeed) {
	w.printf("pub type %s {\n", item.name)
	for _, value := range item.values {
		w.printf("  %s\n", value.ctor)
	}
	w.printf("}\n\n")
	wireType, literal, encode, decode := "String", gleamString, "string", "string"
	if _, isInt := item.values[0].wire.(int); isInt {
		wireType, encode, decode = "Int", "int", "int"
		literal = func(text string) string { return text }
	}
	conversion := strings.ToLower(wireType)
	w.printf("pub fn %s_to_%s(value: %s) -> %s {\n  case value {\n", snake, conversion, item.name, wireType)
	for _, value := range item.values {
		w.printf("    %s -> %s\n", value.ctor, literal(fmt.Sprint(value.wire)))
	}
	w.printf("  }\n}\n\n")
	w.printf("pub fn %s_from_%s(value: %s) -> Result(%s, Nil) {\n  case value {\n", snake, conversion, wireType, item.name)
	for _, value := range item.values {
		w.printf("    %s -> Ok(%s)\n", literal(fmt.Sprint(value.wire)), value.ctor)
	}
	w.printf("    _ -> Error(Nil)\n  }\n}\n")
	if need.encode {
		w.printf("\npub fn encode_%s(value: %s) -> %s.Json {\n  json.%s(%s_to_%s(value))\n}\n", snake, item.name, w.use("json"), encode, snake, conversion)
	}
	if need.decode {
		w.printf("\npub fn %s_decoder() -> %s.Decoder(%s) {\n", snake, w.use("decode"), item.name)
		w.printf("  use value <- decode.then(decode.%s)\n", decode)
		w.printf("  case %s_from_%s(value) {\n    Ok(found) -> decode.success(found)\n", snake, conversion)
		w.printf("    Error(Nil) -> decode.failure(%s, %s)\n  }\n}\n", item.values[0].ctor, gleamString(item.name))
	}
}

func (w *gleamWriter) variantFields(item *variant) []string {
	var names []string
	for _, member := range item.record.entries {
		if member.field != nil {
			names = append(names, member.field.label+": "+w.variable(member.field.label))
		}
	}
	return names
}

func (w *gleamWriter) writeUnion(item *decl, snake string, need codecNeed) {
	w.printf("pub type %s {\n", item.name)
	for _, member := range item.union.variants {
		switch {
		case member.payload != nil:
			w.printf("  %s(%s)\n", member.ctor, w.typeExpr(member.payload))
		case member.record != nil:
			w.printf("  %s%s\n", member.ctor, w.recordFields(member.record))
		default:
			w.printf("  %s\n", member.ctor)
		}
	}
	w.printf("}\n")
	if need.encode {
		w.writeUnionEncoder(item, snake)
	}
	if need.decode {
		w.writeUnionDecoder(item, snake)
	}
}

func (w *gleamWriter) writeUnionEncoder(item *decl, snake string) {
	w.printf("\npub fn encode_%s(value: %s) -> %s.Json {\n  case value {\n", snake, item.name, w.use("json"))
	for _, member := range item.union.variants {
		switch {
		case member.payload != nil:
			w.printf("    %s(inner) -> %s\n", member.ctor, w.encodeApply(member.payload, "inner"))
		case member.record != nil:
			pattern := member.ctor
			if names := w.variantFields(member); len(names) > 0 {
				pattern += "(" + strings.Join(names, ", ") + ")"
			}
			encoded := w.recordEncoder(member.record, func(f *field) string { return w.variable(f.label) })
			w.printf("    %s -> %s\n", pattern, encoded)
		default:
			w.printf("    %s -> %s\n", member.ctor, w.constJSON(member.value))
		}
	}
	w.printf("  }\n}\n")
}

func (w *gleamWriter) writeUnionDecoder(item *decl, snake string) {
	w.printf("\npub fn %s_decoder() -> %s.Decoder(%s) {\n", snake, w.use("decode"), item.name)
	if item.union.discriminator != "" {
		var tags []string
		for _, member := range item.union.variants {
			tags = append(tags, gleamString(asString(member.tag)))
		}
		w.printf("  use tag <- decode.field(%s, %s.tag([%s]))\n  case tag {\n", gleamString(item.union.discriminator), w.runtime(), strings.Join(tags, ", "))
		for index, member := range item.union.variants {
			pattern := tags[index]
			if index == len(item.union.variants)-1 {
				pattern = "_"
			}
			w.printf("    %s -> %s\n", pattern, w.variantDecoder(member))
		}
		w.printf("  }\n}\n")
		return
	}
	var decoders []string
	for _, member := range item.union.variants {
		decoders = append(decoders, w.variantDecoder(member))
	}
	w.printf("  decode.one_of(%s, [%s])\n}\n", decoders[0], strings.Join(decoders[1:], ", "))
}

func (w *gleamWriter) variantDecoder(member *variant) string {
	switch {
	case member.payload != nil:
		return w.use("decode") + ".map(" + w.decoder(member.payload) + ", " + member.ctor + ")"
	case member.record != nil:
		return w.recordDecoder(member.record, member.ctor)
	}
	return w.use("decode") + ".map(" + w.constDecoder(member.value) + ", fn(_) { " + member.ctor + " })"
}

// moduleDecls lists a module's declarations: each component in document
// order, followed by the declarations nested in it.
func (m *gleamModel) moduleDecls(module string) []*decl {
	var result []*decl
	for _, name := range m.schemas.ordered() {
		item := m.decls[name]
		if item == nil || item.module != module {
			continue
		}
		result = append(result, item)
		result = append(result, item.inline...)
	}
	return result
}

func moduleDoc(module string) string {
	switch module {
	case "common":
		return "Schemas that operations under more than one tag use."
	case "unreferenced":
		return "Schemas that no operation refers to."
	}
	return "Schemas that only operations tagged `" + module + "` use."
}

func (m *gleamModel) codecModule(module string) (string, error) {
	w := newWriter(m, module, false)
	for _, item := range m.moduleDecls(module) {
		w.writeDecl(item)
	}
	header := "//// Generated by " + m.cfg.ToolLabel + " from " + m.cfg.SourceLabel + ". Do not edit.\n//// " + moduleDoc(module) + "\n"
	if m.cfg.DocsHint != "" {
		header += "//// " + m.cfg.DocsHint + "\n"
	}
	header += "\n"
	return header + w.importLines() + "\n" + w.out.String(), w.err
}

// formatGleam runs the source through `gleam format`, so the checked-in
// output stays stable under the repository's formatter.
func formatGleam(source string) (string, error) {
	command := exec.CommandContext(context.Background(), "gleam", "format", "--stdin")
	command.Stdin = strings.NewReader(source)
	var stdout, stderr bytes.Buffer
	command.Stdout = &stdout
	command.Stderr = &stderr
	if err := command.Run(); err != nil {
		return "", fmt.Errorf("gleam format: %w: %s", err, stderr.String())
	}
	return stdout.String(), nil
}
