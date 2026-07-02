defmodule Sagents.AgentServerAfterModelPersistenceTest do
  @moduledoc """
  Regression tests for issue #133: display messages must be saved AFTER
  `after_model` middleware hooks run, so that any message transformations
  performed in `after_model` are reflected in the persisted transcript.
  """

  use Sagents.BaseCase, async: false
  use Mimic

  alias Sagents.{Agent, AgentServer, State, Middleware}
  alias LangChain.ChatModels.ChatAnthropic
  alias LangChain.Message
  alias LangChain.Message.ContentPart

  # AgentServer runs execution in a Task, so we need global Mimic mode.
  setup :set_mimic_global

  # Middleware that transforms every assistant message in after_model,
  # prepending "TRANSFORMED: " to the text content.
  defmodule ContentTransformMiddleware do
    @behaviour Middleware

    @impl true
    def after_model(state, _config) do
      transformed =
        Enum.map(state.messages, fn
          %LangChain.Message{role: :assistant} = msg ->
            text = ContentPart.parts_to_string(msg.content) || ""
            %{msg | content: [ContentPart.text!("TRANSFORMED: #{text}")]}

          msg ->
            msg
        end)

      {:ok, %{state | messages: transformed}}
    end
  end

  setup do
    agent_id = "after-model-persist-test-#{System.unique_integer([:positive])}"

    {:ok, model} = ChatAnthropic.new(%{model: "claude-3-5-haiku-latest", api_key: "test"})

    {:ok, agent} =
      Agent.new(%{
        agent_id: agent_id,
        model: model,
        base_system_prompt: "Test agent",
        replace_default_middleware: true,
        middleware: [ContentTransformMiddleware]
      })

    Sagents.TestDisplayMessagePersistenceForwarding.register_test_process(self())

    {:ok, _pid} =
      AgentServer.start_link(
        agent: agent,
        initial_state: State.new!(),
        pubsub: nil,
        conversation_id: "test-conv-#{System.unique_integer([:positive])}",
        display_message_persistence: Sagents.TestDisplayMessagePersistenceForwarding
      )

    {:ok, _server, _ref} = AgentServer.subscribe(agent_id)

    {:ok, agent_id: agent_id}
  end

  describe "display message persistence after after_model" do
    test "saved assistant messages reflect after_model transformations", %{agent_id: agent_id} do
      stub(ChatAnthropic, :call, fn _model, _messages, _callbacks ->
        {:ok, [Message.new_assistant!("Original response")]}
      end)

      :ok = AgentServer.add_message(agent_id, Message.new_user!("Hello"))

      assert_receive {:agent, {:status_changed, :idle, _}}, 5_000

      # Collect all saved messages (user message + assistant message)
      saved = collect_saved_messages()

      assistant_saved =
        Enum.find(saved, fn {msg, _items} -> msg.role == :assistant end)

      assert assistant_saved != nil,
             "Expected an assistant message to be saved, got: #{inspect(saved)}"

      {saved_msg, _display_items} = assistant_saved
      saved_content = ContentPart.parts_to_string(saved_msg.content)

      assert saved_content == "TRANSFORMED: Original response",
             "Expected persisted message to reflect after_model transformation, " <>
               "got: #{inspect(saved_content)}"
    end
  end

  # Collects all {:saved_message, msg, items} currently in the mailbox.
  defp collect_saved_messages do
    collect_saved_messages([])
  end

  defp collect_saved_messages(acc) do
    receive do
      {:saved_message, msg, items} ->
        collect_saved_messages([{msg, items} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
