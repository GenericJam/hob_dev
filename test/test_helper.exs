Mix.ensure_application!(:xmerl)
{:ok, _} = Application.ensure_all_started(:xmerl)
ExUnit.start()
