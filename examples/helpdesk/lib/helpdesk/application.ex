defmodule Helpdesk.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      Helpdesk.Repo,
      {Phoenix.PubSub, name: Helpdesk.PubSub},
      {Oban, Application.fetch_env!(:helpdesk, Oban)}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Helpdesk.Supervisor)
  end
end
