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

  # Middleware that simulates summarization: in before_model, replaces all but
  # the last `keep` messages with a single "[SUMMARY]" assistant message.
  # This shrinks state.messages exactly as Sagents.Middleware.Summarization does.
  defmodule FakeSummarizationMiddleware do
    @behaviour Middleware

    @keep 2

    @impl true
    def before_model(state, _config) do
      if length(state.messages) > @keep do
        recent = Enum.take(state.messages, -@keep)
        summary = LangChain.Message.new_assistant!("[SUMMARY of prior conversation]")
        {:ok, %{state | messages: [summary | recent]}}
      else
        {:ok, state}
      end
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

    {:ok, agent_id: agent_id}
  end

  describe "display message persistence after after_model" do
    test "saved assistant messages reflect after_model transformations", %{agent_id: agent_id} do
      stub(ChatAnthropic, :call, fn _model, _messages, _callbacks ->
        {:ok, [Message.new_assistant!("Original response")]}
      end)

      :ok = AgentServer.add_message(agent_id, Message.new_user!("Hello"))

      # User message is saved synchronously inside add_message
      assert_receive {:saved_message, %Message{role: :user}, _}, 1_000

      # Assistant message is saved after Agent.execute returns (post-after_model).
      assert_receive {:saved_message, %Message{role: :assistant} = saved_msg, _}, 5_000

      saved_content = ContentPart.parts_to_string(saved_msg.content)

      assert saved_content == "TRANSFORMED: Original response",
             "Expected persisted message to reflect after_model transformation, " <>
               "got: #{inspect(saved_content)}"
    end
  end

  describe "display message persistence when before_model shrinks state.messages" do
    test "assistant message is persisted even when summarization reduces the message list" do
      # Seed the state with several prior messages so FakeSummarizationMiddleware
      # has something to collapse. The initial state has 6 messages; after
      # before_model the list will be 3 (1 summary + 2 kept). Without the
      # post-middleware count fix, Enum.drop(messages, 6) would return [] and
      # nothing would be saved.
      prior_messages = [
        Message.new_user!("msg 1"),
        Message.new_assistant!("reply 1"),
        Message.new_user!("msg 2"),
        Message.new_assistant!("reply 2"),
        Message.new_user!("msg 3"),
        Message.new_assistant!("reply 3")
      ]

      agent_id = "summarization-persist-test-#{System.unique_integer([:positive])}"
      {:ok, model} = ChatAnthropic.new(%{model: "claude-3-5-haiku-latest", api_key: "test"})

      {:ok, agent} =
        Agent.new(%{
          agent_id: agent_id,
          model: model,
          base_system_prompt: "Test agent",
          replace_default_middleware: true,
          middleware: [FakeSummarizationMiddleware]
        })

      {:ok, _pid} =
        AgentServer.start_link(
          agent: agent,
          initial_state: State.new!(%{messages: prior_messages}),
          pubsub: nil,
          conversation_id: "summarization-conv-#{System.unique_integer([:positive])}",
          display_message_persistence: Sagents.TestDisplayMessagePersistenceForwarding
        )

      stub(ChatAnthropic, :call, fn _model, _messages, _callbacks ->
        {:ok, [Message.new_assistant!("Summarized reply")]}
      end)

      :ok = AgentServer.add_message(agent_id, Message.new_user!("Continue please"))

      # User message persisted synchronously inside add_message
      assert_receive {:saved_message, %Message{role: :user}, _}, 1_000

      # The new assistant message must be persisted even though FakeSummarizationMiddleware
      # shrank state.messages below the pre-execution count during before_model.
      assert_receive {:saved_message, %Message{role: :assistant} = saved_msg, _}, 5_000

      assert ContentPart.parts_to_string(saved_msg.content) == "Summarized reply",
             "Assistant message should be persisted despite message list shrinking in before_model"
    end
  end
end
