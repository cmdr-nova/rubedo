package daemon

import (
	"encoding/json"
	"strings"

	"albedo/cli/internal/daemon/protocol"
)

type CommandArgument struct {
	Name, Description, Type string
	Choices                 []string
	Required                bool
	field                   protocol.FormField
}
type SessionCommand struct {
	Page                                                          *bool
	Name, Description, Method, ID, Delivery, CommandID, SkillName string
	Arguments                                                     []CommandArgument
	UserTurn                                                      bool
	Operation                                                     protocol.ActionOperation
}

func decodeSessionCommand(raw json.RawMessage) (SessionCommand, error) {
	var discriminator struct {
		Delivery string `json:"delivery"`
	}
	if err := decodeRequired(raw, &discriminator, "delivery"); err != nil {
		return SessionCommand{}, err
	}
	var command protocol.HTTPCommand
	var commandID, skillName string
	if discriminator.Delivery == "input" {
		var input protocol.InputCommand
		if err := decodeRequired(raw, &input); err != nil {
			return SessionCommand{}, err
		}
		command = protocol.HTTPCommand{ID: input.ID, SlashName: input.SlashName, Description: input.Description, Arguments: input.Arguments, CallerPermissions: input.CallerPermissions, Delivery: input.Delivery}
		commandID = input.CommandID
		skillName = value(input.SkillName)
	} else if err := decodeRequired(raw, &command); err != nil {
		return SessionCommand{}, err
	}
	decoded, err := sessionCommandValue(command, commandID)
	decoded.SkillName = skillName
	return decoded, err
}

func sessionCommandValue(command protocol.HTTPCommand, commandID string) (SessionCommand, error) {
	if command.ID == "" || !strings.HasPrefix(command.SlashName, "/") || command.Arguments == nil {
		return SessionCommand{}, fieldError("command")
	}
	result := SessionCommand{
		ID:          command.ID,
		Name:        command.SlashName,
		Description: command.Description,
		Delivery:    command.Delivery,
		Operation:   command.Operation,
	}
	if err := applyCommandDelivery(&result, command, commandID); err != nil {
		return SessionCommand{}, err
	}
	page := isReadCommandPage(command)
	result.Page = &page
	result.Arguments = visibleCommandArguments(command.Arguments)
	return result, nil
}

func applyCommandDelivery(result *SessionCommand, command protocol.HTTPCommand, commandID string) error {
	switch command.Delivery {
	case "input":
		if commandID == "" {
			return fieldError("command ID")
		}
		result.CommandID = commandID
		result.Method = "PUT"
		result.UserTurn = true
		return nil
	case "read", "mutation":
		result.Method = command.Operation.Method
		return nil
	default:
		return fieldError("command delivery")
	}
}

func isReadCommandPage(command protocol.HTTPCommand) bool {
	if command.Delivery != "read" || len(command.Arguments) != 0 {
		return false
	}
	return strings.HasPrefix(command.Operation.PathTemplate, "/extensions/") ||
		command.SlashName == "/ttl" ||
		command.SlashName == "/requests"
}

func visibleCommandArguments(fields []protocol.FormField) []CommandArgument {
	var arguments []CommandArgument
	for _, field := range fields {
		if field.Type == "hidden" {
			continue
		}
		argument := CommandArgument{
			Name:        field.Name,
			Description: field.Description,
			Required:    field.Required,
			Type:        field.Type,
			field:       field,
		}
		for _, choice := range field.Choices {
			argument.Choices = append(argument.Choices, choice.Label)
		}
		arguments = append(arguments, argument)
	}
	return arguments
}
