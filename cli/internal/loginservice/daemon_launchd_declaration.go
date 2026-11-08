package loginservice

import (
	"bytes"
	"encoding/xml"
	"errors"
	"io"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
)

var launchdXMLDeclaration = regexp.MustCompile(`^version[ \t\r\n]*=[ \t\r\n]*(?:"1\.0"|'1\.0')(?:[ \t\r\n]+encoding[ \t\r\n]*=[ \t\r\n]*(?:"[Uu][Tt][Ff]-8"|'[Uu][Tt][Ff]-8'))?(?:[ \t\r\n]+standalone[ \t\r\n]*=[ \t\r\n]*(?:"(?:yes|no)"|'(?:yes|no)'))?$`)
var launchdPlistDoctype = regexp.MustCompile(`^DOCTYPE[ \t\r\n]+plist[ \t\r\n]+PUBLIC[ \t\r\n]+"-//Apple(?: Computer)?//DTD PLIST 1\.0//EN"[ \t\r\n]+"http://www\.apple\.com/DTDs/PropertyList-1\.0\.dtd"[ \t\r\n]*$`)

// External plists are a deliberately small typed subset, not general launchd configuration.
func (s DaemonUnit) parseLaunchdDeclaration(data []byte) (Definition, error) {
	definition, err := s.decodeLaunchdPlist(data)
	if err == nil && !declarationExecutable(definition.Executable) {
		err = errors.New("declaration requires an absolute bin/albedo executable")
	}
	return definition, err
}

func (s DaemonUnit) decodeLaunchdPlist(data []byte) (Definition, error) {
	definition := Definition{}
	decoder := xml.NewDecoder(bytes.NewReader(data))
	var root bool
	var document map[string]any
	var declaration, doctype bool
	for {
		token, err := decoder.Token()
		if err == io.EOF {
			break
		}
		if err != nil {
			return definition, err
		}
		switch token := token.(type) {
		case xml.CharData:
			if strings.TrimSpace(string(token)) != "" {
				return definition, errors.New("unexpected plist text")
			}
		case xml.Comment:
		case xml.ProcInst:
			if root || declaration || doctype || token.Target != "xml" || !launchdXMLDeclaration.MatchString(strings.TrimSpace(string(token.Inst))) {
				return definition, errors.New("unsupported XML declaration")
			}
			declaration = true
		case xml.Directive:
			if root || doctype || !launchdPlistDoctype.MatchString(strings.TrimSpace(string(token))) {
				return definition, errors.New("unsupported plist DOCTYPE")
			}
			doctype = true
		case xml.StartElement:
			if root || token.Name != (xml.Name{Local: "plist"}) || len(token.Attr) != 1 || token.Attr[0].Name != (xml.Name{Local: "version"}) || token.Attr[0].Value != "1.0" {
				return definition, errors.New("invalid plist root")
			}
			root = true
			value, err := readLaunchdXMLValue(decoder, 0)
			if err != nil {
				return definition, err
			}
			var ok bool
			document, ok = value.(map[string]any)
			if !ok {
				return definition, errors.New("plist requires one dictionary")
			}
			end, err := launchdXMLToken(decoder)
			if err != nil || end != (xml.EndElement{Name: xml.Name{Local: "plist"}}) {
				return definition, errors.New("invalid plist end")
			}
		default:
			return definition, errors.New("unexpected XML token")
		}
	}
	expected := map[string]any{"Label": s.name, "RunAtLoad": true, "AbandonProcessGroup": true, "ExitTimeOut": "45", "StandardOutPath": filepath.Join(s.home, "daemon.log"), "StandardErrorPath": filepath.Join(s.home, "daemon.log")}
	if !root || len(document) != len(expected)+3 {
		return definition, errors.New("unsupported plist keys")
	}
	for key, want := range expected {
		value := document[key]
		if key == "ExitTimeOut" {
			integer, ok := value.(launchdXMLInteger)
			if !ok || string(integer) != want {
				return definition, errors.New("invalid plist timeout")
			}
			continue
		}
		if value != want {
			return definition, errors.New("unsupported plist field " + key)
		}
	}
	keepalive, ok := document["KeepAlive"].(map[string]any)
	if !ok || len(keepalive) != 1 || keepalive["SuccessfulExit"] != false {
		return definition, errors.New("unsupported KeepAlive")
	}
	arguments, ok := document["ProgramArguments"].([]string)
	if !ok {
		return definition, errors.New("invalid ProgramArguments")
	}
	executable, shape, err := decodeLaunchdArguments(arguments)
	if err != nil {
		return definition, err
	}
	environment, ok := document["EnvironmentVariables"].(map[string]any)
	if !ok {
		return definition, errors.New("invalid EnvironmentVariables")
	}
	definition = Definition{Executable: executable, CommandShape: shape, Environment: map[string]string{}}
	for key, value := range environment {
		text, ok := value.(string)
		if !ok {
			return definition, errors.New("non-string environment")
		}
		definition.Environment[key] = text
	}
	return definition, s.validateLaunchdDefinition(definition)
}

type launchdXMLInteger string

func launchdXMLToken(decoder *xml.Decoder) (xml.Token, error) {
	for {
		token, err := decoder.Token()
		if err != nil {
			return nil, err
		}
		switch value := token.(type) {
		case xml.Comment:
			continue
		case xml.CharData:
			if strings.TrimSpace(string(value)) == "" {
				continue
			}
		}
		return token, nil
	}
}

func readLaunchdXMLValue(decoder *xml.Decoder, depth int) (any, error) {
	token, err := launchdXMLToken(decoder)
	if err != nil {
		return nil, err
	}
	start, ok := token.(xml.StartElement)
	if !ok || start.Name.Space != "" || len(start.Attr) != 0 || depth > 8 {
		return nil, errors.New("invalid plist element")
	}
	switch start.Name.Local {
	case "dict":
		values := map[string]any{}
		for {
			token, err := launchdXMLToken(decoder)
			if err != nil {
				return nil, err
			}
			if end, ok := token.(xml.EndElement); ok && end.Name == start.Name {
				return values, nil
			}
			keyStart, ok := token.(xml.StartElement)
			if !ok || keyStart.Name != (xml.Name{Local: "key"}) || len(keyStart.Attr) != 0 {
				return nil, errors.New("invalid dictionary key")
			}
			key, err := readLaunchdXMLText(decoder, keyStart)
			if err != nil {
				return nil, err
			}
			if _, exists := values[key]; exists {
				return nil, errors.New("duplicate plist key")
			}
			value, err := readLaunchdXMLValue(decoder, depth+1)
			if err != nil {
				return nil, err
			}
			values[key] = value
		}
	case "array":
		var values []string
		for {
			token, err := launchdXMLToken(decoder)
			if err != nil {
				return nil, err
			}
			if end, ok := token.(xml.EndElement); ok && end.Name == start.Name {
				return values, nil
			}
			element, ok := token.(xml.StartElement)
			if !ok || element.Name != (xml.Name{Local: "string"}) || len(element.Attr) != 0 {
				return nil, errors.New("invalid argument array")
			}
			text, err := readLaunchdXMLText(decoder, element)
			if err != nil {
				return nil, err
			}
			values = append(values, text)
		}
	case "string", "integer", "true", "false":
		text, err := readLaunchdXMLText(decoder, start)
		if err != nil {
			return nil, err
		}
		switch start.Name.Local {
		case "string":
			return text, nil
		case "integer":
			return launchdXMLInteger(text), nil
		default:
			if text != "" {
				return nil, errors.New("nonempty boolean")
			}
			return start.Name.Local == "true", nil
		}
	default:
		return nil, errors.New("unsupported plist value")
	}
}

func readLaunchdXMLText(decoder *xml.Decoder, start xml.StartElement) (string, error) {
	var value strings.Builder
	for {
		token, err := decoder.Token()
		if err != nil {
			return "", err
		}
		switch token := token.(type) {
		case xml.CharData:
			value.Write(token)
		case xml.Comment:
		case xml.EndElement:
			if token.Name == start.Name {
				return value.String(), nil
			}
			return "", errors.New("invalid value end")
		default:
			return "", errors.New("invalid scalar content")
		}
	}
}

var launchdShellSafe = regexp.MustCompile(`^[a-zA-Z0-9,._+:@%/-]+$`)

func launchdShellQuote(word string) string {
	if launchdShellSafe.MatchString(word) {
		return word
	}
	return "'" + strings.ReplaceAll(word, "'", `'\''`) + "'"
}

func decodeLaunchdArguments(arguments []string) (string, CommandShape, error) {
	if len(arguments) != 3 {
		return "", "", errors.New("unsupported launchd arguments")
	}
	if arguments[0] != "/bin/sh" || arguments[1] != "-c" {
		if !filepath.IsAbs(arguments[0]) || !slices.Equal(arguments[1:], []string{"daemon", "--serve"}) {
			return "", "", errors.New("unsupported direct arguments")
		}
		return arguments[0], DirectCommand, nil
	}
	command, ok := strings.CutPrefix(arguments[2], "/bin/wait4path /nix/store && exec ")
	if !ok {
		return "", "", errors.New("unsupported shell wrapper")
	}
	original := command
	var words []string
	for command != "" {
		var word strings.Builder
		if command[0] == '\'' {
			command = command[1:]
			for {
				end := strings.IndexByte(command, '\'')
				if end < 0 {
					return "", "", errors.New("unterminated shell literal")
				}
				word.WriteString(command[:end])
				command = command[end+1:]
				if strings.HasPrefix(command, `\''`) {
					word.WriteByte('\'')
					command = command[3:]
					continue
				}
				break
			}
		} else {
			end := strings.IndexByte(command, ' ')
			if end < 0 {
				end = len(command)
			}
			word.WriteString(command[:end])
			command = command[end:]
			if !launchdShellSafe.MatchString(word.String()) {
				return "", "", errors.New("unsupported shell word")
			}
		}
		words = append(words, word.String())
		if command == "" {
			break
		}
		if command[0] != ' ' || len(command) == 1 {
			return "", "", errors.New("unsupported shell separation")
		}
		command = command[1:]
	}
	if len(words) != 3 || !declarationExecutable(words[0]) || words[1] != "daemon" || words[2] != "--serve" {
		return "", "", errors.New("unsupported wrapper arguments")
	}
	encoded := make([]string, len(words))
	for i, word := range words {
		encoded[i] = launchdShellQuote(word)
	}
	if strings.Join(encoded, " ") != original {
		return "", "", errors.New("noncanonical shell arguments")
	}
	return words[0], WaitForPathCommand, nil
}

// launchctl's observed shell requirement metadata has one fixed nested block.
func validLaunchdLWCR(lines []string) bool {
	fields := map[string]string{}
	requirements := map[string]string{}
	inRequirements, closedRequirements := false, false
	for _, line := range lines {
		if line == "\t\t\"reqs\" => {" {
			if inRequirements || closedRequirements {
				return false
			}
			inRequirements = true
			continue
		}
		if line == "\t\t}" {
			if !inRequirements {
				return false
			}
			inRequirements = false
			closedRequirements = true
			continue
		}
		prefix := "\t\t"
		target := fields
		if inRequirements {
			prefix = "\t\t\t"
			target = requirements
		}
		if !strings.HasPrefix(line, prefix) || strings.HasPrefix(line, prefix+"\t") {
			return false
		}
		key, value, ok := strings.Cut(strings.TrimPrefix(line, prefix), " => ")
		if !ok {
			return false
		}
		if _, exists := target[key]; exists {
			return false
		}
		target[key] = value
	}
	return !inRequirements && closedRequirements && len(fields) == 3 && fields[`"vers"`] == "1" && fields[`"comp"`] == "1" && fields[`"ccat"`] == "0" && len(requirements) == 2 && requirements[`"signing-identifier"`] == `"com.apple.sh"` && requirements[`"validation-category"`] == "1"
}
