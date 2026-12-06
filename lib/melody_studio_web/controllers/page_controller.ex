defmodule MelodyStudioWeb.PageController do
  use MelodyStudioWeb, :controller

  def home(conn, _params) do
    render(conn, :home)
  end

  # The deploy proxy asks this path before it sends traffic to a new container.
  def up(conn, _params), do: text(conn, "ok")
end
