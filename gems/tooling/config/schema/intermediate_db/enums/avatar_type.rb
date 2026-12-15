# frozen_string_literal: true

Migrations::Tooling::Schema.enum :avatar_type do
  value :custom, 1
  value :gravatar, 2
end
