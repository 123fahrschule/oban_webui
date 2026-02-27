defmodule ObanWebUI.JobsTest do
  use ExUnit.Case, async: true

  alias ObanWebUI.Jobs

  test "available_job_actions returns expected actions per state" do
    assert Jobs.available_job_actions("available") == ~w(cancel delete)
    assert Jobs.available_job_actions("scheduled") == ~w(cancel delete)
    assert Jobs.available_job_actions("executing") == ~w(cancel)
    assert Jobs.available_job_actions("retryable") == ~w(retry cancel delete)
    assert Jobs.available_job_actions("completed") == ~w(retry delete)
    assert Jobs.available_job_actions("cancelled") == ~w(retry delete)
    assert Jobs.available_job_actions("discarded") == ~w(retry delete)
    assert Jobs.available_job_actions("unknown") == ~w(delete)
  end

  test "job_action_allowed? validates action against state" do
    assert Jobs.job_action_allowed?("completed", "retry")
    assert Jobs.job_action_allowed?("completed", "delete")
    refute Jobs.job_action_allowed?("completed", "cancel")
    refute Jobs.job_action_allowed?("executing", "retry")
    refute Jobs.job_action_allowed?("available", nil)
  end
end
