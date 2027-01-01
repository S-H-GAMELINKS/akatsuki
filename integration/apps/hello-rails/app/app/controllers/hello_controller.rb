class HelloController < ApplicationController
  def index
    visit = Visit.create!(path: request.path)
    render json: {
      message: "Hello from Rails #{Rails.version} on seL4 Microkit!",
      ruby: RUBY_DESCRIPTION,
      database: "#{ActiveRecord::Base.connection.adapter_name} #{SQLite3::SQLITE_VERSION}",
      visit_id: visit.id,
      visits: Visit.count,
      time: Time.current
    }
  end
end
