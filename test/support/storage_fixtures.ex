defmodule Clay.StorageFixtures do
  @moduledoc false
  import Clay.AccountsFixtures

  def project_fixture(directory) do
    actor = user_scope_fixture()

    {:ok, project} = Clay.Projects.create(actor, "Storage test", workspace: directory)

    {actor, project}
  end
end
