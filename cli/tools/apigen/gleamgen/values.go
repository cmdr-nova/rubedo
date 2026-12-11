package gleamgen

import (
	"fmt"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"unicode/utf8"
)

var base64Samples = []string{"", "aGk=", "AAECAwQ="}

func (w *gleamWriter) samples(b bounds, pattern, format string) ([]string, error) {
	candidates, err := w.sampleCandidates(b, pattern, format)
	if candidates == nil || err != nil {
		return nil, err
	}
	var kept []string
	for _, sample := range candidates {
		if fits(b, sample) {
			kept = append(kept, sample)
		}
	}
	if len(kept) == 0 {
		return nil, fmt.Errorf("gleamgen: no sample for pattern %q or format %q fits its bounds", pattern, format)
	}
	return kept, nil
}

// fits reports whether a sample meets a string's length and byte bounds.
func fits(b bounds, sample string) bool {
	length := utf8.RuneCountInString(sample)
	return length >= b.minLength && (b.maxLength == nil || length <= *b.maxLength) &&
		len(sample) >= b.minBytes && (b.maxBytes == nil || len(sample) <= *b.maxBytes)
}

// sampleCandidates returns the fixed samples for a pattern, format or
// base64 string, or nil when the string takes generated text.
func (w *gleamWriter) sampleCandidates(b bounds, pattern, format string) ([]string, error) {
	switch {
	case pattern != "":
		found, ok := w.model.cfg.PatternSamples[pattern]
		if !ok {
			return nil, fmt.Errorf("gleamgen: pattern %q has no configured PatternSamples", pattern)
		}
		matcher, err := regexp.Compile(pattern)
		if err != nil {
			return nil, err
		}
		for _, sample := range found {
			if !matcher.MatchString(sample) {
				return nil, fmt.Errorf("gleamgen: sample %q does not match pattern %q", sample, pattern)
			}
		}
		return found, nil
	case format != "" && w.model.cfg.FormatSamples[format] != nil:
		return w.model.cfg.FormatSamples[format], nil
	case b.base64:
		return base64Samples, nil
	}
	return nil, nil
}

func (w *gleamWriter) pick(options []string) string {
	return w.use("gen") + ".pick(" + options[0] + ", [" + strings.Join(options[1:], ", ") + "])"
}

func (w *gleamWriter) textGenerator(b bounds) string {
	samples, err := w.samples(b, b.pattern, b.format)
	if err != nil {
		w.fail(err)
		return ""
	}
	if samples != nil {
		var literals []string
		for _, sample := range samples {
			literals = append(literals, gleamString(sample))
		}
		return w.pick(literals)
	}
	return fmt.Sprintf("%s.text(min_length: %d, max_length: %s, min_bytes: %d, max_bytes: %s)",
		w.use("gen"), b.minLength, w.someInt(b.maxLength), b.minBytes, w.someInt(b.maxBytes))
}

func (w *gleamWriter) keyGenerator(b bounds) string {
	if b.keyPattern == "" {
		return w.use("gen") + ".key()"
	}
	return w.textGenerator(bounds{pattern: b.keyPattern, format: b.keyFormat})
}

func (w *gleamWriter) valuesRef(item *decl) string {
	name := snakeName(item.name) + "()"
	if item.module == w.module {
		return name
	}
	w.imports["values:"+item.module] = true
	return item.module + "_values." + name
}

func (w *gleamWriter) generator(built *gleamType) string {
	b := built.bounds
	switch built.kind {
	case kindString:
		return w.textGenerator(b)
	case kindInt:
		return fmt.Sprintf("%s.integer(minimum: %s, maximum: %s)", w.use("gen"), w.someInt64(b.minimum), w.someInt64(b.maximum))
	case kindFloat:
		return fmt.Sprintf("%s.number(minimum: %s, maximum: %s)", w.use("gen"), w.someFloat(b.minFloat), w.someFloat(b.maxFloat))
	case kindBool:
		return w.use("qcheck") + ".bool()"
	case kindDynamic:
		return w.use("gen") + ".json_value()"
	case kindNil:
		return w.use("qcheck") + ".return(Nil)"
	case kindNamed:
		return w.valuesRef(built.decl)
	case kindList:
		return fmt.Sprintf("%s.list_of(%s, min_items: %d, max_items: %s)", w.use("gen"), w.generator(built.elem), b.minItems, w.someInt(b.maxItems))
	case kindDict:
		return fmt.Sprintf("%s.dict_of(%s, %s, max_properties: %s)", w.use("gen"), w.keyGenerator(b), w.generator(built.elem), w.someInt(b.maxProps))
	case kindOption:
		return w.use("qcheck") + ".option_from(" + w.generator(built.elem) + ")"
	case kindTuple:
		first := w.generator(built.prefix[0])
		if built.rest == nil {
			return w.use("qcheck") + ".tuple2(" + first + ", " + w.generator(built.prefix[1]) + ")"
		}
		var limit *int
		if b.maxItems != nil {
			rest := *b.maxItems - 1
			limit = &rest
		}
		rest := fmt.Sprintf("%s.list_of(%s, min_items: %d, max_items: %s)", w.use("gen"), w.generator(built.rest), max(b.minItems-1, 0), w.someInt(limit))
		return w.use("qcheck") + ".tuple2(" + first + ", " + rest + ")"
	}
	panic("gleamgen: unknown type kind")
}

func (w *gleamWriter) fieldGenerator(item *field) string {
	inner := w.generator(item.inner)
	switch item.mode {
	case modeNullable, modeOptional:
		return w.use("qcheck") + ".option_from(" + inner + ")"
	case modePatch:
		return w.use("gen") + ".patch(" + inner + ")"
	case modeRequired:
	}
	return inner
}

func (w *gleamWriter) wrapPresent(item *field, generator string) string {
	switch item.mode {
	case modeNullable, modeOptional:
		return w.use("qcheck") + ".map(" + generator + ", " + w.use("option") + ".Some)"
	case modePatch:
		return w.use("qcheck") + ".map(" + generator + ", " + w.runtime() + ".Set)"
	case modeRequired:
	}
	return generator
}

// underlying follows aliases to the type a value of built holds.
func underlying(built *gleamType) *gleamType {
	for built.kind == kindNamed && built.decl.kind == declAlias {
		built = built.decl.alias
	}
	return built
}

func (w *gleamWriter) literal(built *gleamType, value any) string {
	built = underlying(built)
	if built.kind == kindNamed && built.decl.kind == declEnum {
		for _, member := range built.decl.values {
			if member.wire == value {
				return w.wire(built.decl.module) + member.ctor
			}
		}
		w.fail(fmt.Errorf("gleamgen: %v is not a value of %s", value, built.decl.name))
		return ""
	}
	switch constant := value.(type) {
	case string:
		return gleamString(constant)
	case int:
		return strconv.Itoa(constant)
	}
	w.fail(fmt.Errorf("gleamgen: unsupported constant %v (%T)", value, value))
	return ""
}

func overlayBounds(base bounds, schema *omap) bounds {
	extra := boundsOf(schema)
	if schema.has("minimum") {
		base.minimum, base.minFloat = extra.minimum, extra.minFloat
	}
	if schema.has("maximum") {
		base.maximum, base.maxFloat = extra.maximum, extra.maxFloat
	}
	if schema.has("maxLength") {
		base.maxLength = extra.maxLength
	}
	if schema.has("minLength") {
		base.minLength = extra.minLength
	}
	if schema.has("pattern") {
		base.pattern = extra.pattern
	}
	if schema.has("minItems") {
		base.minItems = extra.minItems
	}
	if schema.has("maxItems") {
		base.maxItems = extra.maxItems
	}
	return base
}

func (w *gleamWriter) enumSubset(built *gleamType, keep func(any) bool) string {
	var ctors []string
	for _, member := range built.decl.values {
		if keep(member.wire) {
			ctors = append(ctors, w.wire(built.decl.module)+member.ctor)
		}
	}
	if len(ctors) == 0 {
		w.fail(fmt.Errorf("gleamgen: a generator branch leaves %s no values", built.decl.name))
		return ""
	}
	return w.pick(ctors)
}

// constrained generates values of built that also meet schema, a narrower
// schema an if/then/else branch or a refinement gives.
func (w *gleamWriter) constrained(built *gleamType, schema *omap) string {
	if schema == nil {
		return w.generator(built)
	}
	base := underlying(built)
	if base.kind == kindNamed && base.decl.kind == declEnum && schema.has("enum") {
		allowed := schema.list("enum")
		return w.enumSubset(base, func(value any) bool { return slices.Contains(allowed, value) })
	}
	switch base.kind {
	case kindString, kindInt, kindFloat, kindList:
		narrowed := *base
		narrowed.bounds = overlayBounds(base.bounds, schema)
		return w.generator(&narrowed)
	case kindBool, kindDynamic, kindDict, kindTuple, kindNamed, kindOption, kindNil:
	}
	return w.generator(built)
}

func (w *gleamWriter) branchGenerator(item *field, choice *branch) string {
	if choice == nil {
		return w.fieldGenerator(item)
	}
	if choice.negate == item.key {
		base := underlying(item.inner)
		return w.wrapPresent(item, w.enumSubset(base, func(value any) bool { return value != choice.excluded }))
	}
	schema := choice.overrides[item.key]
	if schema == nil && !choice.required[item.key] {
		return w.fieldGenerator(item)
	}
	if schema != nil && isNullSchema(schema) {
		return w.use("qcheck") + ".return(" + w.use("option") + ".None)"
	}
	if schema != nil && schema.has("const") {
		return w.wrapPresent(item, w.use("qcheck")+".return("+w.literal(item.inner, schema.get("const"))+")")
	}
	return w.wrapPresent(item, w.constrained(item.inner, schema))
}

func (w *gleamWriter) recordChain(built *record, ctor string, choice *branch) string {
	var parameters, args, applies []string
	for _, item := range built.entries {
		if item.field == nil {
			continue
		}
		name := w.variable(item.field.label)
		parameters = append(parameters, "use "+name+" <- qcheck.parameter")
		args = append(args, item.field.label+": "+name)
		applies = append(applies, "|> qcheck.apply("+w.branchGenerator(item.field, choice)+")")
	}
	w.use("qcheck")
	if len(args) == 0 {
		return "qcheck.return(" + ctor + ")"
	}
	return "qcheck.return({\n" + strings.Join(parameters, "\n") + "\n" + ctor + "(" + strings.Join(args, ", ") + ")\n})\n" + strings.Join(applies, "\n")
}

func (w *gleamWriter) recordGenerator(built *record, ctor string) string {
	if len(built.branches) == 0 {
		return w.recordChain(built, ctor, nil)
	}
	var chains []string
	for index := range built.branches {
		chains = append(chains, w.recordChain(built, ctor, &built.branches[index]))
	}
	if len(chains) == 1 {
		return chains[0]
	}
	return w.use("qcheck") + ".from_generators(" + chains[0] + ", [" + strings.Join(chains[1:], ", ") + "])"
}

func (w *gleamWriter) writeGenerator(item *decl) {
	snake := snakeName(item.name)
	qualified := w.wire(item.module) + item.name
	var body string
	switch item.kind {
	case declAlias:
		body = w.generator(item.alias)
	case declRecord:
		body = w.recordGenerator(item.record, qualified)
	case declEnum:
		body = w.enumSubset(&gleamType{kind: kindNamed, decl: item}, func(any) bool { return true })
	case declUnion:
		var variants []string
		for _, member := range item.union.variants {
			ctor := w.wire(item.module) + member.ctor
			switch {
			case member.payload != nil:
				variants = append(variants, w.use("qcheck")+".map("+w.generator(member.payload)+", "+ctor+")")
			case member.record != nil:
				variants = append(variants, w.recordGenerator(member.record, ctor))
			default:
				variants = append(variants, w.use("qcheck")+".return("+ctor+")")
			}
		}
		body = variants[0]
		if len(variants) > 1 {
			body = w.use("qcheck") + ".from_generators(" + variants[0] + ", [" + strings.Join(variants[1:], ", ") + "])"
		}
	}
	w.printf("\npub fn %s() -> %s.Generator(%s) {\n%s\n}\n", snake, w.use("qcheck"), qualified, body)
}

func (m *gleamModel) valuesModule(module string) (string, error) {
	w := newWriter(m, module, true)
	for _, item := range m.moduleDecls(module) {
		w.writeGenerator(item)
	}
	header := "//// Generated by " + m.cfg.ToolLabel + " from " + m.cfg.SourceLabel + ". Do not edit.\n//// qcheck generators for the " + m.cfg.WirePackage + "/" + module + " types. Every value\n//// meets its schema, so its encoding validates against " + m.cfg.SourceLabel + ".\n\n"
	return header + w.importLines() + "\n" + w.out.String(), w.err
}

// ambiguous reports whether a value of the declaration can hold an
// undiscriminated union, whose decoder takes the first member that accepts
// the JSON; such a value round-trips its encoding but may not round-trip
// its variant.
func (m *gleamModel) ambiguous(item *decl, seen map[*decl]bool) bool {
	if seen[item] {
		return false
	}
	seen[item] = true
	types, undiscriminated := declTypes(item)
	if undiscriminated {
		return true
	}
	for len(types) > 0 {
		built := types[0]
		types = types[1:]
		switch built.kind {
		case kindNamed:
			if m.ambiguous(built.decl, seen) {
				return true
			}
		case kindList, kindDict, kindOption:
			types = append(types, built.elem)
		case kindTuple:
			types = append(types, built.prefix...)
			if built.rest != nil {
				types = append(types, built.rest)
			}
		case kindString, kindInt, kindFloat, kindBool, kindDynamic, kindNil:
		}
	}
	return false
}

// declTypes lists the types a declaration's values hold directly, and
// reports whether the declaration is an undiscriminated union.
func declTypes(item *decl) ([]*gleamType, bool) {
	var types []*gleamType
	switch item.kind {
	case declAlias:
		types = append(types, item.alias)
	case declRecord:
		types = append(types, recordTypes(item.record)...)
	case declUnion:
		if item.union.discriminator == "" {
			return nil, true
		}
		for _, member := range item.union.variants {
			if member.payload != nil {
				types = append(types, member.payload)
			}
			if member.record != nil {
				types = append(types, recordTypes(member.record)...)
			}
		}
	case declEnum:
	}
	return types, false
}

func recordTypes(built *record) []*gleamType {
	var result []*gleamType
	for _, item := range built.entries {
		if item.field != nil {
			result = append(result, item.field.inner)
		}
	}
	return result
}

func gleamBool(value bool) string {
	if value {
		return "True"
	}
	return "False"
}

func (m *gleamModel) casesModule() string {
	w := newWriter(m, casesModule, true)
	var cases []string
	for _, name := range m.schemas.ordered() {
		item := m.decls[name]
		if item == nil {
			continue
		}
		snake := snakeName(item.name)
		wire := w.wire(item.module)
		cases = append(cases, fmt.Sprintf("%s.case_of(%s, %s, %sencode_%s, %s%s_decoder(), exact: %s)",
			w.use("gen"), gleamString(name), w.valuesRef(item), wire, snake, wire, snake,
			gleamBool(!m.ambiguous(item, map[*decl]bool{}))))
	}
	header := "//// Generated by " + m.cfg.ToolLabel + " from " + m.cfg.SourceLabel + ". Do not edit.\n//// One case for every component schema: its generator, encoder and decoder.\n\n"
	body := "\n/// Every component schema, in document order.\npub fn all() -> List(gen.Case) {\n  [\n" + strings.Join(cases, ",\n") + "\n  ]\n}\n"
	return header + w.importLines() + "\n" + body
}
