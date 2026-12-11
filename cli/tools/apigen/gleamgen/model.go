package gleamgen

// The Gleam codec generator reads an OpenAPI document in document order and
// builds a model of Gleam declarations from its component schemas:
// records, enumerations, unions and aliases. codecs.go writes the wire
// codec modules from that model and values.go writes optional qcheck
// value generator modules.

import (
	"errors"
	"fmt"
	"maps"
	"slices"
	"sort"
	"strconv"
	"strings"
	"unicode"

	"go.yaml.in/yaml/v3"
)

// omap is a YAML mapping that keeps its keys in document order, so generated
// fields and declarations follow the contract's own order.
type omap struct {
	keys []string
	vals map[string]any
}

func (m *omap) get(key string) any {
	if m == nil {
		return nil
	}
	return m.vals[key]
}

func (m *omap) ordered() []string {
	if m == nil {
		return nil
	}
	return m.keys
}

func (m *omap) has(key string) bool {
	if m == nil {
		return false
	}
	_, ok := m.vals[key]
	return ok
}

func (m *omap) str(key string) string {
	s, _ := m.get(key).(string)
	return s
}

func (m *omap) sub(key string) *omap {
	s, _ := m.get(key).(*omap)
	return s
}

func (m *omap) list(key string) []any {
	s, _ := m.get(key).([]any)
	return s
}

// asOmap returns value as a mapping, or nil when it is not one.
func asOmap(value any) *omap {
	m, _ := value.(*omap)
	return m
}

// asString returns value as a string, or "" when it is not one.
func asString(value any) string {
	s, _ := value.(string)
	return s
}

func loadOrdered(data []byte) (*omap, error) {
	var document yaml.Node
	if err := yaml.Unmarshal(data, &document); err != nil {
		return nil, err
	}
	value, err := nodeValue(document.Content[0])
	if err != nil {
		return nil, err
	}
	root, ok := value.(*omap)
	if !ok {
		return nil, errors.New("openapi document is not a mapping")
	}
	return root, nil
}

func nodeValue(node *yaml.Node) (any, error) {
	switch node.Kind {
	case yaml.AliasNode:
		return nodeValue(node.Alias)
	case yaml.MappingNode:
		result := &omap{vals: map[string]any{}}
		for index := 0; index+1 < len(node.Content); index += 2 {
			key := node.Content[index].Value
			value, err := nodeValue(node.Content[index+1])
			if err != nil {
				return nil, err
			}
			result.keys = append(result.keys, key)
			result.vals[key] = value
		}
		return result, nil
	case yaml.SequenceNode:
		result := make([]any, 0, len(node.Content))
		for _, child := range node.Content {
			value, err := nodeValue(child)
			if err != nil {
				return nil, err
			}
			result = append(result, value)
		}
		return result, nil
	case yaml.DocumentNode, yaml.ScalarNode:
	}
	var value any
	if err := node.Decode(&value); err != nil {
		return nil, err
	}
	return value, nil
}

type typeKind int

const (
	kindString typeKind = iota
	kindInt
	kindFloat
	kindBool
	kindDynamic
	kindList
	kindDict
	kindTuple
	kindNamed
	kindOption
	kindNil
)

type bounds struct {
	minLength, minBytes   int
	maxLength, maxBytes   *int
	pattern, format       string
	base64                bool
	minimum, maximum      *int64
	minFloat, maxFloat    *float64
	minItems              int
	maxItems, maxProps    *int
	keyPattern, keyFormat string
}

// gleamType is the Gleam type of a value position. A tuple has fixed
// prefix items and, when rest is set, any number of rest items after them.
type gleamType struct {
	kind   typeKind
	elem   *gleamType
	prefix []*gleamType
	rest   *gleamType
	decl   *decl
	bounds bounds
}

type declKind int

const (
	declAlias declKind = iota
	declRecord
	declEnum
	declUnion
)

type decl struct {
	name        string
	module      string
	component   string
	description string
	kind        declKind
	alias       *gleamType
	record      *record
	values      []enumValue
	union       *union
	inline      []*decl
	parent      *decl
}

type enumValue struct {
	wire any
	ctor string
}

type fieldMode int

const (
	// modeRequired is a present, non-null field.
	modeRequired fieldMode = iota
	// modeNullable is a present field that may be null: Option.
	modeNullable
	// modeOptional may be absent, and null when nullable: Option, omitted
	// when None.
	modeOptional
	// modePatch may be absent, null or a value: Patch.
	modePatch
)

type field struct {
	key, label string
	inner      *gleamType
	mode       fieldMode
	nullable   bool
	schema     *omap
}

// entry is one property of a record: a field, or a constant the encoder
// writes and the decoder checks.
type entry struct {
	key      string
	constant any
	required bool
	field    *field
}

// branch narrows a record's generator. if/then/else gives two branches and
// an anyOf refinement one; decoders do not enforce either.
type branch struct {
	overrides map[string]*omap
	required  map[string]bool
	negate    string
	excluded  any
}

type record struct {
	entries  []entry
	closed   bool
	branches []branch
}

type union struct {
	discriminator string
	variants      []*variant
}

// variant is one member of a union: a wrapped payload, an inline record,
// or a constant.
type variant struct {
	ctor    string
	tag     any
	payload *gleamType
	record  *record
	unit    bool
	value   any
}

type codecNeed struct {
	encode bool
	decode bool
}

type gleamModel struct {
	cfg        Config
	doc        *omap
	schemas    *omap
	modules    map[string]string
	referenced map[string]bool
	needs      map[string]codecNeed
	patches    map[string]bool
	decls      map[string]*decl
	building   map[string]bool
	order      []*decl
	typeNames  map[string]bool
	ctorNames  map[string]string
	funcNames  map[string]string
	moduleList []string
}

func newGleamModel(data []byte, cfg Config) (*gleamModel, error) {
	doc, err := loadOrdered(data)
	if err != nil {
		return nil, err
	}
	schemas := doc.sub("components").sub("schemas")
	model := &gleamModel{
		cfg:       cfg,
		doc:       doc,
		schemas:   schemas,
		patches:   map[string]bool{},
		decls:     map[string]*decl{},
		building:  map[string]bool{},
		typeNames: map[string]bool{},
		ctorNames: map[string]string{},
		funcNames: map[string]string{},
	}
	model.assignModules()
	model.findPatches()
	for _, name := range schemas.ordered() {
		if cfg.OmitUnreferenced && !model.referenced[name] {
			continue
		}
		if _, err := model.component(name); err != nil {
			return nil, err
		}
	}
	return model, nil
}

// assignModules places each component schema in the module of the one
// operation tag that reaches it, in common when several tags reach it, and
// in unreferenced when no operation does. A module imports only common, so
// the modules form no cycle. It also records request/response reachability
// so directional codec modes emit only the encoders and decoders needed.
func (m *gleamModel) assignModules() {
	tags := map[string]map[string]bool{}
	reqUsed := map[string]bool{}
	respUsed := map[string]bool{}
	m.referenced = map[string]bool{}
	for _, entry := range m.operations() {
		req := map[string]bool{}
		m.reach(entry.pathItem.get("parameters"), req)
		m.reach(entry.op.get("parameters"), req)
		m.reach(entry.op.get("requestBody"), req)
		resp := map[string]bool{}
		m.reach(entry.op.get("responses"), resp)

		opTags := entry.op.list("tags")
		for name := range req {
			reqUsed[name] = true
			m.referenced[name] = true
			recordTags(tags, name, opTags)
		}
		for name := range resp {
			respUsed[name] = true
			m.referenced[name] = true
			recordTags(tags, name, opTags)
		}
	}
	m.modules = map[string]string{}
	m.needs = map[string]codecNeed{}
	seen := map[string]bool{}
	for _, name := range m.schemas.ordered() {
		if m.cfg.OmitUnreferenced && !m.referenced[name] {
			continue
		}
		module := "common"
		switch {
		case !m.referenced[name]:
			module = "unreferenced"
		case len(tags[name]) == 1:
			for tag := range tags[name] {
				module = moduleName(tag)
			}
		}
		m.modules[name] = module
		m.needs[name] = m.directionNeed(name, reqUsed[name], respUsed[name])
		if !seen[module] {
			seen[module] = true
			m.moduleList = append(m.moduleList, module)
		}
	}
	sort.Strings(m.moduleList)
}

func recordTags(tags map[string]map[string]bool, name string, opTags []any) {
	if tags[name] == nil {
		tags[name] = map[string]bool{}
	}
	for _, tag := range opTags {
		tags[name][asString(tag)] = true
	}
}

func (m *gleamModel) directionNeed(name string, inReq, inResp bool) codecNeed {
	if !m.referenced[name] {
		return codecNeed{encode: true, decode: true}
	}
	switch m.cfg.Mode {
	case CodecServer:
		return codecNeed{encode: inResp, decode: inReq}
	case CodecClient:
		return codecNeed{encode: inReq, decode: inResp}
	case CodecBoth:
	}
	return codecNeed{encode: true, decode: true}
}

func (m *gleamModel) codecNeed(item *decl) codecNeed {
	root := item
	for root.parent != nil {
		root = root.parent
	}
	return m.needs[root.component]
}

type operationRef struct {
	pathItem *omap
	op       *omap
}

func isHTTPMethod(method string) bool {
	switch method {
	case "get", "put", "post", "delete", "options", "head", "patch", "trace", "query":
		return true
	}
	return false
}

// operations lists every operation of the document together with its path item.
func (m *gleamModel) operations() []operationRef {
	var result []operationRef
	paths := m.doc.sub("paths")
	for _, path := range paths.ordered() {
		item := paths.sub(path)
		for _, method := range item.ordered() {
			if !isHTTPMethod(method) {
				continue
			}
			if operation := item.sub(method); operation != nil {
				result = append(result, operationRef{pathItem: item, op: operation})
			}
		}
	}
	return result
}

// moduleName is the Gleam module name of an operation tag: lower case, with
// each run of other characters, such as a hyphen, turned into an underscore.
func moduleName(tag string) string {
	return labelName(strings.ToLower(tag))
}

// reach adds every component schema value references, directly or through
// shared responses, parameters and request bodies.
func (m *gleamModel) reach(value any, reached map[string]bool) {
	switch node := value.(type) {
	case *omap:
		if ref := node.str("$ref"); ref != "" {
			m.reachRef(ref, reached)
			return
		}
		for _, key := range node.ordered() {
			if key != "examples" && key != "example" {
				m.reach(node.get(key), reached)
			}
		}
	case []any:
		for _, child := range node {
			m.reach(child, reached)
		}
	}
}

func (m *gleamModel) reachRef(ref string, reached map[string]bool) {
	parts := strings.Split(strings.TrimPrefix(ref, "#/"), "/")
	if len(parts) != 3 || parts[0] != "components" {
		return
	}
	if parts[1] != "schemas" {
		m.reach(m.doc.sub("components").sub(parts[1]).get(parts[2]), reached)
		return
	}
	if !reached[parts[2]] {
		reached[parts[2]] = true
		m.reach(m.schemas.get(parts[2]), reached)
	}
}

// findPatches marks the schemas whose absent and null fields differ: those
// named *Patch and those a PATCH operation takes as its body.
func (m *gleamModel) findPatches() {
	for _, name := range m.schemas.ordered() {
		if strings.HasSuffix(name, "Patch") {
			m.patches[name] = true
		}
	}
	paths := m.doc.sub("paths")
	for _, path := range paths.ordered() {
		operation := paths.sub(path).sub("patch")
		content := operation.sub("requestBody").sub("content")
		if content == nil {
			continue
		}
		for _, media := range content.ordered() {
			if ref := content.sub(media).sub("schema").str("$ref"); ref != "" {
				m.patches[refName(ref)] = true
			}
		}
	}
}

func refName(ref string) string {
	return strings.TrimPrefix(ref, "#/components/schemas/")
}

func (m *gleamModel) resolve(node *omap) *omap {
	for node != nil && node.has("$ref") {
		node = m.schemas.sub(refName(node.str("$ref")))
	}
	return node
}

// component returns the declaration of a component schema, building it on
// first use.
func (m *gleamModel) component(name string) (*decl, error) {
	if built, ok := m.decls[name]; ok {
		return built, nil
	}
	if m.building[name] {
		return nil, fmt.Errorf("gleamgen: schema %s refers to itself; recursive schemas need a generator rule", name)
	}
	m.building[name] = true
	node := m.schemas.sub(name)
	if node == nil {
		return nil, fmt.Errorf("gleamgen: missing schema %s", name)
	}
	if !isUpperName(name) {
		return nil, fmt.Errorf("gleamgen: schema %s is not a Gleam type name", name)
	}
	ctx := scope{module: m.modules[name], patch: m.patches[name]}
	result, err := m.declare(node, name, ctx, nil)
	if err != nil {
		return nil, err
	}
	result.component = name
	result.description = node.str("description")
	m.decls[name] = result
	m.order = append(m.order, result)
	return result, nil
}

// scope carries what nested schemas inherit: the module, whether absent
// and null differ, and the declaration that owns nested declarations.
type scope struct {
	module string
	patch  bool
	parent *decl
}

// declare makes a named declaration for node: a record, union or
// enumeration when node is one, and otherwise an alias.
func (m *gleamModel) declare(node *omap, name string, ctx scope, parent *decl) (*decl, error) {
	if err := m.claimType(name); err != nil {
		return nil, err
	}
	result := &decl{name: name, module: ctx.module, parent: parent}
	ctx.parent = result
	built, nullable, err := m.typeOf(node, name, ctx, result)
	if err != nil {
		return nil, err
	}
	if built == nil {
		if nullable {
			return nil, fmt.Errorf("gleamgen: %s: a nullable record, union or enumeration needs a named member", name)
		}
		return result, nil
	}
	if nullable {
		built = &gleamType{kind: kindOption, elem: built}
	}
	result.kind = declAlias
	result.alias = built
	return result, nil
}

func (m *gleamModel) claimType(name string) error {
	if m.typeNames[name] {
		return fmt.Errorf("gleamgen: Gleam type %s is generated twice; rename a schema or a field", name)
	}
	m.typeNames[name] = true
	if owner, taken := m.ctorNames[name]; taken {
		return fmt.Errorf("gleamgen: Gleam name %s is both a type and a constructor of %s", name, owner)
	}
	return m.claimFunctions(name)
}

func (m *gleamModel) claimFunctions(name string) error {
	snake := snakeName(name)
	if owner, taken := m.funcNames[snake]; taken {
		return fmt.Errorf("gleamgen: types %s and %s share the function name %s", owner, name, snake)
	}
	m.funcNames[snake] = name
	return nil
}

func (m *gleamModel) claimCtor(ctor, owner string) error {
	if !isUpperName(ctor) {
		return fmt.Errorf("gleamgen: %s is not a Gleam constructor name (in %s)", ctor, owner)
	}
	if other, taken := m.ctorNames[ctor]; taken {
		return fmt.Errorf("gleamgen: constructor %s is generated for both %s and %s", ctor, other, owner)
	}
	if m.typeNames[ctor] && ctor != owner {
		return fmt.Errorf("gleamgen: constructor %s of %s is also a type name", ctor, owner)
	}
	m.ctorNames[ctor] = owner
	return nil
}

func typeList(node *omap) []string {
	switch kind := node.get("type").(type) {
	case string:
		return []string{kind}
	case []any:
		var result []string
		for _, member := range kind {
			result = append(result, asString(member))
		}
		return result
	}
	return nil
}

// withoutNull drops "null" from a type list and reports whether it was there.
func withoutNull(list []string) ([]string, bool) {
	var result []string
	found := false
	for _, member := range list {
		if member == "null" {
			found = true
		} else {
			result = append(result, member)
		}
	}
	return result, found
}

func isNullSchema(node any) bool {
	schema, ok := node.(*omap)
	return ok && schema.get("type") == "null"
}

// isConstraint reports whether an anyOf or oneOf member only narrows the
// object it sits in (required sets, property bounds) rather than giving a
// shape of its own.
func isConstraint(member *omap) bool {
	for _, key := range member.ordered() {
		switch key {
		case "required", "not", "description":
		case "properties":
			properties := member.sub("properties")
			for _, name := range properties.ordered() {
				property := properties.sub(name)
				if property.has("type") || property.has("$ref") || property.has("anyOf") || property.has("oneOf") {
					return false
				}
			}
		default:
			return false
		}
	}
	return true
}

func allConstraints(members []any) bool {
	if len(members) == 0 {
		return false
	}
	for _, member := range members {
		schema, ok := member.(*omap)
		if !ok || !isConstraint(schema) {
			return false
		}
	}
	return true
}

// isObject reports whether a schema is a record: it names properties, or
// it is a closed object with none. An open object without properties is a
// dictionary.
func isObject(node *omap) bool {
	if node.has("properties") || (node.has("allOf") && wrapped(node) == nil) {
		return true
	}
	kinds, _ := withoutNull(typeList(node))
	return len(kinds) == 1 && kinds[0] == "object" && isFalse(node.get("additionalProperties"))
}

// annotations are the keywords a wrapper may add to the schema it wraps
// without changing what the schema accepts.
var annotations = map[string]bool{
	"allOf": true, "description": true, "title": true, "default": true, "examples": true,
	"readOnly": true, "writeOnly": true, "deprecated": true,
}

// wrapped returns the reference an allOf of one reference wraps, which the
// contract uses to describe a property with a component schema.
func wrapped(node *omap) *omap {
	members := node.list("allOf")
	if len(members) != 1 {
		return nil
	}
	for _, key := range node.ordered() {
		if !annotations[key] {
			return nil
		}
	}
	member := asOmap(members[0])
	if !member.has("$ref") {
		return nil
	}
	return member
}

// isFalse reports whether a schema keyword is the boolean false.
func isFalse(value any) bool {
	flag, ok := value.(bool)
	return ok && !flag
}

// typeOf maps a schema to a Gleam type. When owner is set, a record, union
// or enumeration becomes that declaration and typeOf returns nil.
func (m *gleamModel) typeOf(node *omap, hint string, ctx scope, owner *decl) (*gleamType, bool, error) {
	if node == nil {
		return &gleamType{kind: kindDynamic}, false, nil
	}
	if ref := reference(node); ref != "" {
		target, err := m.component(refName(ref))
		if err != nil {
			return nil, false, err
		}
		return &gleamType{kind: kindNamed, decl: target}, false, nil
	}
	if isNullSchema(node) {
		return &gleamType{kind: kindNil}, false, nil
	}
	kinds, nullable := withoutNull(typeList(node))
	if members, memberNull, ok := alternatives(node); ok {
		nullable = nullable || memberNull
		if len(members) == 1 {
			built, inner, err := m.typeOf(members[0], hint, ctx, owner)
			return built, nullable || inner, err
		}
		return nil, nullable, m.unionOf(members, hint, ctx, owner)
	}
	if values, null, ok := enumValues(node); ok {
		return nil, nullable || null, m.enumOf(values, hint, owner)
	}
	if isObject(node) {
		return nil, nullable, m.objectOf(node, hint, ctx, owner)
	}
	if len(kinds) > 1 {
		members := make([]*omap, 0, len(kinds))
		for _, kind := range kinds {
			members = append(members, &omap{keys: []string{"type"}, vals: map[string]any{"type": kind}})
		}
		return nil, nullable, m.unionOf(members, hint, ctx, owner)
	}
	kind := ""
	if len(kinds) == 1 {
		kind = kinds[0]
	}
	built, err := m.scalarOf(node, kind, hint, ctx)
	return built, nullable, err
}

// reference returns the component a schema refers to, directly or through a
// wrapper, or "".
func reference(node *omap) string {
	if member := wrapped(node); member != nil {
		return member.str("$ref")
	}
	return node.str("$ref")
}

// enumValues returns the non-null values of an enumeration and whether it
// also allows null. Outside an object property or a union member, a constant
// is an enumeration of one value.
func enumValues(node *omap) ([]any, bool, bool) {
	if node.has("const") && !node.has("enum") {
		return []any{node.get("const")}, false, true
	}
	values := node.list("enum")
	if values == nil {
		return nil, false, false
	}
	kept := slices.DeleteFunc(slices.Clone(values), func(value any) bool { return value == nil })
	return kept, len(kept) < len(values), true
}

// alternatives returns the non-null members of a schema's anyOf or oneOf
// when they give shapes of their own, and whether one member was null.
func alternatives(node *omap) ([]*omap, bool, bool) {
	if isObject(node) {
		return nil, false, false
	}
	for _, keyword := range []string{"anyOf", "oneOf"} {
		members := node.list(keyword)
		if len(members) == 0 || allConstraints(members) {
			continue
		}
		var rest []*omap
		nullable := false
		for _, member := range members {
			if isNullSchema(member) {
				nullable = true
			} else {
				rest = append(rest, asOmap(member))
			}
		}
		return rest, nullable, true
	}
	return nil, false, false
}

func (m *gleamModel) scalarOf(node *omap, kind, hint string, ctx scope) (*gleamType, error) {
	result := &gleamType{bounds: boundsOf(node)}
	switch kind {
	case "string":
		result.kind = kindString
	case "integer":
		result.kind = kindInt
	case "number":
		result.kind = kindFloat
	case "boolean":
		result.kind = kindBool
	case "array":
		return m.arrayOf(node, hint, ctx)
	case "object":
		result.kind = kindDict
		values := node.get("additionalProperties")
		if schema, ok := values.(*omap); ok {
			elem, nullable, err := m.child(schema, hint+"Value", ctx, ctx.parent)
			if err != nil {
				return nil, err
			}
			result.elem = optional(elem, nullable)
		} else {
			result.elem = &gleamType{kind: kindDynamic}
		}
		if names := node.sub("propertyNames"); names != nil {
			result.bounds.keyPattern = names.str("pattern")
			result.bounds.keyFormat = names.str("format")
		}
	case "":
		result.kind = kindDynamic
	default:
		return nil, fmt.Errorf("gleamgen: %s: unsupported type %q", hint, kind)
	}
	return result, nil
}

func optional(built *gleamType, nullable bool) *gleamType {
	if nullable && !isNullable(built) {
		return &gleamType{kind: kindOption, elem: built}
	}
	return built
}

// isNullable reports whether a type already holds null itself, such as an
// alias of an Option, so a field does not wrap it in a second Option.
func isNullable(built *gleamType) bool {
	switch built.kind {
	case kindOption, kindDynamic, kindNil:
		return true
	case kindNamed:
		return built.decl.kind == declAlias && isNullable(built.decl.alias)
	case kindString, kindInt, kindFloat, kindBool, kindList, kindDict, kindTuple:
	}
	return false
}

// child maps a nested schema, giving any declaration it needs the name hint.
func (m *gleamModel) child(node *omap, hint string, ctx scope, parent *decl) (*gleamType, bool, error) {
	if node == nil {
		return &gleamType{kind: kindDynamic}, false, nil
	}
	if node.has("$ref") {
		return m.typeOf(node, hint, ctx, nil)
	}
	if needsDecl(node) {
		if err := m.claimType(hint); err != nil {
			return nil, false, err
		}
		child := &decl{name: hint, module: ctx.module, parent: parent}
		nested := ctx
		nested.parent = child
		built, nullable, err := m.typeOf(node, hint, nested, child)
		if err != nil {
			return nil, false, err
		}
		if built != nil {
			// The schema turned out not to need a declaration of its own.
			delete(m.typeNames, hint)
			delete(m.funcNames, snakeName(hint))
			return built, nullable, nil
		}
		root := parent
		for root.parent != nil {
			root = root.parent
		}
		root.inline = append(root.inline, child)
		return &gleamType{kind: kindNamed, decl: child}, nullable, nil
	}
	return m.typeOf(node, hint, ctx, nil)
}

// needsDecl reports whether a nested schema could become a record, union
// or enumeration of its own.
func needsDecl(node *omap) bool {
	if node.has("enum") || node.has("const") || isObject(node) {
		return true
	}
	kinds, _ := withoutNull(typeList(node))
	if len(kinds) > 1 {
		return true
	}
	for _, keyword := range []string{"anyOf", "oneOf"} {
		members := node.list(keyword)
		count := 0
		single := (*omap)(nil)
		for _, member := range members {
			if !isNullSchema(member) {
				count++
				single, _ = member.(*omap)
			}
		}
		if count > 1 {
			return true
		}
		if count == 1 && !single.has("$ref") {
			return needsDecl(single)
		}
	}
	return false
}

func (m *gleamModel) arrayOf(node *omap, hint string, ctx scope) (*gleamType, error) {
	result := &gleamType{kind: kindList, bounds: boundsOf(node)}
	if prefix := node.list("prefixItems"); prefix != nil {
		result.kind = kindTuple
		for index, item := range prefix {
			elem, nullable, err := m.child(asOmap(item), hint+"Item"+strconv.Itoa(index+1), ctx, ctx.parent)
			if err != nil {
				return nil, err
			}
			result.prefix = append(result.prefix, optional(elem, nullable))
		}
		if items, ok := node.get("items").(*omap); ok {
			elem, nullable, err := m.child(items, hint+"Item", ctx, ctx.parent)
			if err != nil {
				return nil, err
			}
			result.rest = optional(elem, nullable)
		}
		headAndRest := len(result.prefix) == 1 && result.rest != nil
		pair := len(result.prefix) == 2 && result.rest == nil
		if !headAndRest && !pair {
			return nil, fmt.Errorf("gleamgen: %s: only [first, ..rest] and [first, second] tuples are supported", hint)
		}
		return result, nil
	}
	items, _ := node.get("items").(*omap)
	elem, nullable, err := m.child(items, hint+"Item", ctx, ctx.parent)
	if err != nil {
		return nil, err
	}
	result.elem = optional(elem, nullable)
	return result, nil
}

func intValue(value any) (int64, bool) {
	switch number := value.(type) {
	case int:
		return int64(number), true
	case int64:
		return number, true
	case uint64:
		return int64(number), true //nolint:gosec // G115: schema bounds fit in int64
	case float64:
		if number == float64(int64(number)) {
			return int64(number), true
		}
	}
	return 0, false
}

func floatValue(value any) (float64, bool) {
	switch number := value.(type) {
	case int:
		return float64(number), true
	case int64:
		return float64(number), true
	case float64:
		return number, true
	}
	return 0, false
}

func boundsOf(node *omap) bounds {
	var result bounds
	if value, ok := intValue(node.get("minLength")); ok {
		result.minLength = int(value)
	}
	if value, ok := intValue(node.get("maxLength")); ok {
		limit := int(value)
		result.maxLength = &limit
	}
	if value, ok := intValue(node.get("x-min-utf8-bytes")); ok {
		result.minBytes = int(value)
	}
	if value, ok := intValue(node.get("x-max-utf8-bytes")); ok {
		limit := int(value)
		result.maxBytes = &limit
	}
	result.pattern = node.str("pattern")
	result.format = node.str("format")
	result.base64 = node.str("contentEncoding") == "base64"
	if value, ok := intValue(node.get("minimum")); ok {
		result.minimum = &value
	}
	if value, ok := intValue(node.get("maximum")); ok {
		result.maximum = &value
	}
	if value, ok := floatValue(node.get("minimum")); ok {
		result.minFloat = &value
	}
	if value, ok := floatValue(node.get("maximum")); ok {
		result.maxFloat = &value
	}
	if value, ok := intValue(node.get("minItems")); ok {
		result.minItems = int(value)
	}
	if value, ok := intValue(node.get("maxItems")); ok {
		limit := int(value)
		result.maxItems = &limit
	}
	if value, ok := intValue(node.get("maxProperties")); ok {
		limit := int(value)
		result.maxProps = &limit
	}
	return result
}

func (m *gleamModel) enumOf(values []any, hint string, target *decl) error {
	if target == nil {
		return fmt.Errorf("gleamgen: %s: enumeration without a declaration", hint)
	}
	target.kind = declEnum
	for _, value := range values {
		switch value.(type) {
		case string, int:
		default:
			return fmt.Errorf("gleamgen: %s: enumeration value %v (%T) is neither a string nor an integer", hint, value, value)
		}
		ctor := target.name + upperCamel(fmt.Sprint(value))
		if err := m.claimCtor(ctor, target.name); err != nil {
			return err
		}
		target.values = append(target.values, enumValue{wire: value, ctor: ctor})
	}
	if len(target.values) == 0 {
		return fmt.Errorf("gleamgen: %s: enumeration without values", hint)
	}
	return nil
}

type objectParts struct {
	properties  []string
	schemas     map[string]*omap
	required    map[string]bool
	conditions  []*omap
	refinements []*omap
	shapes      []*omap
	closed      bool
}

// flatten merges an object schema with its allOf members.
func (m *gleamModel) flatten(node *omap, parts *objectParts) {
	node = m.resolve(node)
	for _, member := range node.list("allOf") {
		schema := asOmap(member)
		if schema.has("if") {
			parts.conditions = append(parts.conditions, schema)
			continue
		}
		m.flatten(schema, parts)
	}
	properties := node.sub("properties")
	for _, key := range properties.ordered() {
		if _, seen := parts.schemas[key]; !seen {
			parts.properties = append(parts.properties, key)
		}
		parts.schemas[key] = properties.sub(key)
	}
	for _, key := range node.list("required") {
		parts.required[asString(key)] = true
	}
	if members := node.list("anyOf"); allConstraints(members) {
		for _, member := range members {
			parts.refinements = append(parts.refinements, asOmap(member))
		}
	}
	if members := node.list("oneOf"); allConstraints(members) {
		for _, member := range members {
			parts.shapes = append(parts.shapes, asOmap(member))
		}
	}
}

func (m *gleamModel) partsOf(node *omap) *objectParts {
	parts := &objectParts{schemas: map[string]*omap{}, required: map[string]bool{}}
	m.flatten(node, parts)
	parts.closed = isFalse(node.get("additionalProperties")) || isFalse(node.get("unevaluatedProperties"))
	return parts
}

func (m *gleamModel) objectOf(node *omap, hint string, ctx scope, target *decl) error {
	if target == nil {
		return fmt.Errorf("gleamgen: %s: object without a declaration", hint)
	}
	parts := m.partsOf(node)
	if len(parts.shapes) > 0 {
		return m.shapeUnion(parts, target, ctx)
	}
	target.kind = declRecord
	built, err := m.recordOf(parts, parts.properties, nil, target.name, ctx, target)
	if err != nil {
		return err
	}
	target.record = built
	return nil
}

// recordOf builds a record from the merged properties keys. extra names
// properties the record requires beyond the object's own required list.
func (m *gleamModel) recordOf(parts *objectParts, keys []string, extra map[string]bool, prefix string, ctx scope, parent *decl) (*record, error) {
	result := &record{closed: parts.closed}
	labels := map[string]bool{}
	for _, key := range keys {
		schema := parts.schemas[key]
		required := parts.required[key] || extra[key]
		if schema.has("const") || (required && isNullSchema(schema)) {
			// A required property that only holds null is a constant null.
			result.entries = append(result.entries, entry{key: key, constant: schema.get("const"), required: required})
			continue
		}
		inner, nullable, err := m.child(schema, prefix+upperCamel(key), ctx, parent)
		if err != nil {
			return nil, err
		}
		if nullable && isNullable(inner) {
			nullable = false
		}
		mode := modeOf(required, nullable, ctx.patch)
		label := labelName(key)
		if labels[label] {
			return nil, fmt.Errorf("gleamgen: %s: two properties share the label %s", prefix, label)
		}
		labels[label] = true
		result.entries = append(result.entries, entry{key: key, required: required, field: &field{
			key: key, label: label, inner: inner, mode: mode, nullable: nullable, schema: schema,
		}})
	}
	branches, err := branchesOf(parts)
	if err != nil {
		return nil, fmt.Errorf("gleamgen: %s: %w", prefix, err)
	}
	result.branches = branches
	return result, nil
}

// modeOf chooses how a field holds absence and null.
func modeOf(required, nullable, patch bool) fieldMode {
	switch {
	case required && nullable:
		return modeNullable
	case !required && nullable && patch:
		return modePatch
	case !required:
		return modeOptional
	}
	return modeRequired
}

func branchesOf(parts *objectParts) ([]branch, error) {
	base := branch{overrides: map[string]*omap{}, required: map[string]bool{}}
	if len(parts.refinements) > 0 {
		first := parts.refinements[0]
		properties := first.sub("properties")
		for _, key := range properties.ordered() {
			base.overrides[key] = properties.sub(key)
		}
		for _, key := range first.list("required") {
			base.required[asString(key)] = true
		}
	}
	if len(parts.conditions) == 0 {
		if len(base.overrides) == 0 && len(base.required) == 0 {
			return nil, nil
		}
		return []branch{base}, nil
	}
	if len(parts.conditions) > 1 {
		return nil, errors.New("only one if/then/else is supported")
	}
	condition := parts.conditions[0]
	test := condition.sub("if").sub("properties")
	if len(test.ordered()) != 1 || !test.sub(test.ordered()[0]).has("const") {
		return nil, errors.New("an if must test one property against a constant")
	}
	key := test.ordered()[0]
	value := test.sub(key).get("const")
	then := branch{overrides: maps.Clone(base.overrides), required: maps.Clone(base.required)}
	otherwise := branch{overrides: maps.Clone(base.overrides), required: maps.Clone(base.required), negate: key, excluded: value}
	then.overrides[key] = &omap{keys: []string{"const"}, vals: map[string]any{"const": value}}
	for _, pair := range []struct {
		target *branch
		node   *omap
	}{{&then, condition.sub("then")}, {&otherwise, condition.sub("else")}} {
		properties := pair.node.sub("properties")
		for _, name := range properties.ordered() {
			pair.target.overrides[name] = properties.sub(name)
		}
		for _, name := range pair.node.list("required") {
			pair.target.required[asString(name)] = true
		}
	}
	return []branch{then, otherwise}, nil
}

// shapeUnion turns an object whose oneOf members only choose required sets
// into a union with one record per member. A member's record leaves out
// the properties that only other members require.
func (m *gleamModel) shapeUnion(parts *objectParts, target *decl, ctx scope) error {
	target.kind = declUnion
	target.union = &union{}
	sets := make([]map[string]bool, len(parts.shapes))
	for index, shape := range parts.shapes {
		sets[index] = map[string]bool{}
		for _, key := range shape.list("required") {
			sets[index][asString(key)] = true
		}
	}
	for index := range parts.shapes {
		keys, name := shapeKeys(parts, sets, index)
		ctor := target.name + upperCamel(name)
		if err := m.claimCtor(ctor, target.name); err != nil {
			return err
		}
		built, err := m.recordOf(parts, keys, sets[index], ctor, ctx, target)
		if err != nil {
			return err
		}
		target.union.variants = append(target.union.variants, &variant{ctor: ctor, record: built})
	}
	return nil
}

// shapeKeys lists the properties of one oneOf shape, leaving out those
// only other shapes require, and names the shape after the first property
// it alone requires.
func shapeKeys(parts *objectParts, sets []map[string]bool, index int) ([]string, string) {
	var keys []string
	name := ""
	for _, key := range parts.properties {
		if !sets[index][key] && requiredElsewhere(sets, key, index) {
			continue
		}
		keys = append(keys, key)
		if name == "" && sets[index][key] && !parts.schemas[key].has("const") && !requiredElsewhere(sets, key, index) {
			name = key
		}
	}
	if name == "" {
		name = strconv.Itoa(index + 1)
	}
	return keys, name
}

// requiredElsewhere reports whether another member also requires key.
func requiredElsewhere(sets []map[string]bool, key string, index int) bool {
	for other, set := range sets {
		if other != index && set[key] {
			return true
		}
	}
	return false
}

// unionOf builds a union of several non-null members. A member constant
// that every member sets to a distinct value discriminates it; otherwise
// a decoder tries the members in order. When several constants qualify,
// "type" wins, then "kind", then the first in alphabetical order.
func (m *gleamModel) unionOf(members []*omap, hint string, ctx scope, target *decl) error {
	if target == nil {
		return fmt.Errorf("gleamgen: %s: union without a declaration", hint)
	}
	target.kind = declUnion
	target.union = &union{discriminator: m.discriminator(members)}
	names := m.memberNames(members)
	for index, member := range members {
		item, err := m.variantOf(member, names[index], target, ctx)
		if err != nil {
			return err
		}
		target.union.variants = append(target.union.variants, item)
	}
	return nil
}

func (m *gleamModel) constants(member *omap) map[string]any {
	resolved := m.resolve(member)
	if resolved == nil || !isObject(resolved) {
		return nil
	}
	parts := m.partsOf(resolved)
	result := map[string]any{}
	for _, key := range parts.properties {
		if schema := parts.schemas[key]; schema.has("const") && parts.required[key] {
			result[key] = schema.get("const")
		}
	}
	return result
}

func (m *gleamModel) discriminator(members []*omap) string {
	sets := make([]map[string]any, len(members))
	for index, member := range members {
		sets[index] = m.constants(member)
		if len(sets[index]) == 0 {
			return ""
		}
	}
	var candidates []string
	for key := range sets[0] {
		seen := map[string]bool{}
		distinct := true
		for _, set := range sets {
			value, ok := set[key].(string)
			if !ok || seen[value] {
				distinct = false
				break
			}
			seen[value] = true
		}
		if distinct {
			candidates = append(candidates, key)
		}
	}
	for _, preferred := range []string{"type", "kind"} {
		if slices.Contains(candidates, preferred) {
			return preferred
		}
	}
	sort.Strings(candidates)
	if len(candidates) > 0 {
		return candidates[0]
	}
	return ""
}

// memberNames names each undiscriminated inline object member, numbering
// the members whose names would collide.
func (m *gleamModel) memberNames(members []*omap) []string {
	names := make([]string, len(members))
	counts := map[string]int{}
	for index, member := range members {
		if isObject(member) && !member.has("$ref") {
			names[index] = m.memberName(m.partsOf(member), index)
			counts[names[index]]++
		}
	}
	for index, name := range names {
		if counts[name] > 1 {
			names[index] = "Object" + strconv.Itoa(index+1)
		}
		if names[index] == "" {
			names[index] = "Value" + strconv.Itoa(index+1)
		}
	}
	return names
}

func (m *gleamModel) variantOf(member *omap, memberName string, target *decl, ctx scope) (*variant, error) {
	result := &variant{}
	if target.union.discriminator != "" {
		result.tag = m.constants(member)[target.union.discriminator]
	}
	tag, tagged := result.tag.(string)
	switch {
	case member.has("$ref"):
		result.ctor = target.name + refName(member.str("$ref"))
		if tagged {
			result.ctor = target.name + upperCamel(tag)
		}
		built, _, err := m.typeOf(member, result.ctor, ctx, nil)
		if err != nil {
			return nil, err
		}
		result.payload = built
	case member.has("const") && !isObject(member):
		result.unit = true
		result.value = member.get("const")
		result.ctor = target.name + upperCamel(fmt.Sprint(result.value))
	case isObject(member):
		if !tagged {
			tag = memberName
		}
		result.ctor = target.name + upperCamel(tag)
		return result, m.recordVariant(member, result, target, ctx)
	default:
		kinds, _ := withoutNull(typeList(member))
		result.ctor = target.name + memberName
		if len(kinds) == 1 {
			result.ctor = target.name + jsonTypeName(kinds[0])
		}
		built, nullable, err := m.child(member, result.ctor+"Value", ctx, target)
		if err != nil {
			return nil, err
		}
		result.payload = optional(built, nullable)
	}
	if err := m.claimCtor(result.ctor, target.name); err != nil {
		return nil, err
	}
	return result, nil
}

// recordVariant gives an inline object member a record of its own.
func (m *gleamModel) recordVariant(member *omap, result *variant, target *decl, ctx scope) error {
	parts := m.partsOf(member)
	if len(parts.shapes) > 0 {
		return fmt.Errorf("gleamgen: %s: a union member with oneOf shapes", result.ctor)
	}
	if err := m.claimCtor(result.ctor, target.name); err != nil {
		return err
	}
	built, err := m.recordOf(parts, parts.properties, nil, result.ctor, ctx, target)
	if err != nil {
		return err
	}
	result.record = built
	return nil
}

// memberName names an undiscriminated inline object member after a
// constant it sets, or else the first property it requires.
func (m *gleamModel) memberName(parts *objectParts, index int) string {
	for _, key := range parts.properties {
		if value, ok := parts.schemas[key].get("const").(string); ok {
			return value
		}
	}
	for _, key := range parts.properties {
		if parts.required[key] && !parts.schemas[key].has("enum") {
			return key
		}
	}
	return "Object" + strconv.Itoa(index+1)
}

func jsonTypeName(kind string) string {
	switch kind {
	case "string":
		return "String"
	case "integer":
		return "Int"
	case "number":
		return "Float"
	case "boolean":
		return "Bool"
	case "array":
		return "List"
	case "object":
		return "Object"
	}
	return upperCamel(kind)
}

func isUpperName(name string) bool {
	if name == "" || !unicode.IsUpper(rune(name[0])) {
		return false
	}
	for _, char := range name {
		if !asciiAlnum(char) {
			return false
		}
	}
	return true
}

// asciiAlnum reports whether char is an ASCII letter or digit, the only
// characters a generated Gleam name holds.
func asciiAlnum(char rune) bool {
	return char < unicode.MaxASCII && (unicode.IsLetter(char) || unicode.IsDigit(char))
}

// upperCamel joins the alphanumeric runs of text, each starting upper case.
func upperCamel(text string) string {
	var out strings.Builder
	upper := true
	for _, char := range text {
		if !asciiAlnum(char) {
			upper = true
			continue
		}
		if upper {
			out.WriteRune(unicode.ToUpper(char))
			upper = false
		} else {
			out.WriteRune(char)
		}
	}
	if out.Len() == 0 {
		return "Empty"
	}
	return out.String()
}

// snakeName converts a type name to a function name: ACPMCPServer becomes
// acpmcp_server and SessionIDs session_ids.
func snakeName(name string) string {
	runes := []rune(name)
	var out strings.Builder
	for index, char := range runes {
		if unicode.IsUpper(char) && index > 0 {
			previous := runes[index-1]
			if unicode.IsLower(previous) || unicode.IsDigit(previous) {
				out.WriteRune('_')
			} else if unicode.IsUpper(previous) && lowerRun(runes, index+1) > 1 {
				out.WriteRune('_')
			}
		}
		out.WriteRune(unicode.ToLower(char))
	}
	return out.String()
}

func lowerRun(runes []rune, from int) int {
	count := 0
	for index := from; index < len(runes) && unicode.IsLower(runes[index]); index++ {
		count++
	}
	return count
}

var gleamKeywords = map[string]bool{
	"as": true, "assert": true, "auto": true, "case": true, "const": true, "delegate": true,
	"derive": true, "echo": true, "else": true, "fn": true, "if": true, "implement": true,
	"import": true, "let": true, "macro": true, "opaque": true, "panic": true, "pub": true,
	"test": true, "todo": true, "type": true, "use": true,
}

// labelName is a property's Gleam label: snake case, and never a keyword.
func labelName(key string) string {
	var out strings.Builder
	for _, char := range snakeName(key) {
		if asciiAlnum(char) {
			out.WriteRune(char)
		} else {
			out.WriteRune('_')
		}
	}
	label := strings.Trim(out.String(), "_")
	if label == "" || unicode.IsDigit(rune(label[0])) {
		label = "field_" + label
	}
	if gleamKeywords[label] {
		label += "_"
	}
	return label
}
